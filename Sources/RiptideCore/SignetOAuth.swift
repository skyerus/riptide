import Foundation

/// A structured inline ```` ```signet-connect ```` markdown block emitted by an agent when it needs
/// an external MCP integration connected through Agent Signet.
///
/// Security invariant: Untrusted chat markdown NEVER supplies authorize URLs, token URLs, or client IDs.
/// Riptide only reads validated identifiers (`integration`, `instance`, optional `reason`/`label`) and
/// fetches real provider status and PKCE authorize URLs out-of-band directly from the host's Agent Signet Hub
/// over `_riptide/signet/status` and `_riptide/signet/oauth/start`.
public struct SignetConnectBlock: Equatable, Sendable {
    public let integrationID: String
    public let instanceID: String
    public let label: String?
    public let reason: String?
    public let scopes: String?

    public init?(jsonSource: String) {
        guard let data = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let rawIntegration = ((object["integration"] as? String)
            ?? (object["integration_id"] as? String)
            ?? (object["integrationId"] as? String)
            ?? (object["provider"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let integration = rawIntegration, Self.isValidIdentifier(integration) else {
            return nil
        }
        let rawInstance = ((object["instance"] as? String)
            ?? (object["instance_id"] as? String)
            ?? (object["instanceId"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let resolvedInstance: String
        if let rawInstance, !rawInstance.isEmpty {
            guard Self.isValidIdentifier(rawInstance) else { return nil }
            resolvedInstance = rawInstance
        } else {
            resolvedInstance = "personal"
        }
        let cleanLabel = (object["label"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReason = ((object["reason"] as? String) ?? (object["summary"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScopes = (object["scopes"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        self.integrationID = integration
        self.instanceID = resolvedInstance
        self.label = cleanLabel?.isEmpty == false ? cleanLabel : nil
        self.reason = cleanReason?.isEmpty == false ? cleanReason : nil
        self.scopes = cleanScopes?.isEmpty == false ? cleanScopes : nil
    }

    public var id: String { "\(integrationID)/\(instanceID)" }

    public static func isValidIdentifier(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,63}/) != nil
    }
}

public struct SignetConnectedInstance: Equatable, Hashable, Identifiable, Sendable {
    public let upstreamID: String
    public let integrationID: String
    public let instanceID: String
    public let accountID: String
    public let label: String
    public let transport: String

    public var id: String { upstreamID.isEmpty ? "\(integrationID)/\(instanceID)" : upstreamID }

    public init(
        upstreamID: String,
        integrationID: String,
        instanceID: String,
        accountID: String,
        label: String,
        transport: String = "http"
    ) {
        self.upstreamID = upstreamID
        self.integrationID = integrationID
        self.instanceID = instanceID
        self.accountID = accountID
        self.label = label
        self.transport = transport
    }

    init?(wire: JSON) {
        guard let integrationID = wire["integrationId"]?.string, !integrationID.isEmpty else {
            return nil
        }
        let instanceID = wire["instanceId"]?.string ?? "default"
        let upstreamID = wire["upstreamId"]?.string ?? "\(integrationID)/\(instanceID)"
        self.init(
            upstreamID: upstreamID,
            integrationID: integrationID,
            instanceID: instanceID,
            accountID: wire["accountId"]?.string ?? "",
            label: wire["label"]?.string ?? upstreamID,
            transport: wire["transport"]?.string ?? "http"
        )
    }
}

public struct SignetOAuthProvider: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let defaultScopes: String
    public let configured: Bool
    public let credentialSource: String
    public let connectedInstances: [SignetConnectedInstance]

    public var isConnected: Bool { !connectedInstances.isEmpty }

    public init(
        id: String,
        name: String,
        description: String,
        defaultScopes: String,
        configured: Bool,
        credentialSource: String = "",
        connectedInstances: [SignetConnectedInstance] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.defaultScopes = defaultScopes
        self.configured = configured
        self.credentialSource = credentialSource
        self.connectedInstances = connectedInstances
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty,
              let name = wire["name"]?.string, !name.isEmpty else {
            return nil
        }
        let instances = (wire["connectedInstances"]?.array ?? []).compactMap(SignetConnectedInstance.init(wire:))
        self.init(
            id: id,
            name: name,
            description: wire["description"]?.string ?? "",
            defaultScopes: wire["defaultScopes"]?.string ?? "",
            configured: wire["configured"] == .boolean(true),
            credentialSource: wire["credentialSource"]?.string ?? "",
            connectedInstances: instances
        )
    }
}

public struct SignetConnectedAccount: Equatable, Hashable, Identifiable, Sendable {
    public let accountID: String
    public let provider: String
    public let label: String
    public let authType: String
    public let upstreams: [String]

    public var id: String { accountID }

    public init(accountID: String, provider: String, label: String, authType: String, upstreams: [String]) {
        self.accountID = accountID
        self.provider = provider
        self.label = label
        self.authType = authType
        self.upstreams = upstreams
    }

    init?(wire: JSON) {
        guard let accountID = wire["accountId"]?.string, !accountID.isEmpty else { return nil }
        let upstreams = (wire["upstreams"]?.array ?? []).compactMap(\.string)
        self.init(
            accountID: accountID,
            provider: wire["provider"]?.string ?? "",
            label: wire["label"]?.string ?? accountID,
            authType: wire["authType"]?.string ?? "",
            upstreams: upstreams
        )
    }
}

public struct SignetOAuthStatus: Equatable, Sendable {
    public let hubOnline: Bool
    public let providers: [SignetOAuthProvider]
    public let accounts: [SignetConnectedAccount]

    public init(hubOnline: Bool, providers: [SignetOAuthProvider], accounts: [SignetConnectedAccount]) {
        self.hubOnline = hubOnline
        self.providers = providers
        self.accounts = accounts
    }

    public func provider(id: String) -> SignetOAuthProvider? {
        providers.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    public func connectedInstance(integrationID: String, instanceID: String) -> SignetConnectedInstance? {
        provider(id: integrationID)?.connectedInstances.first {
            $0.instanceID.caseInsensitiveCompare(instanceID) == .orderedSame
        }
    }

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true) else { return nil }
        let providers = (wire["providers"]?.array ?? []).compactMap(SignetOAuthProvider.init(wire:))
        let accounts = (wire["accounts"]?.array ?? []).compactMap(SignetConnectedAccount.init(wire:))
        self.init(
            hubOnline: wire["hubOnline"] != .boolean(false),
            providers: providers,
            accounts: accounts
        )
    }
}

public struct SignetOAuthStart: Equatable, Sendable {
    public static let callbackScheme = "riptide"
    public static let defaultRedirectURI = "riptide://signet/oauth/callback"

    public let authorizeURL: URL
    public let state: String
    public let redirectURI: String
    public let accountID: String
    public let integrationID: String
    public let instanceID: String
    public let providerName: String
    public let scopes: String

    public init(
        authorizeURL: URL,
        state: String,
        redirectURI: String,
        accountID: String,
        integrationID: String,
        instanceID: String,
        providerName: String,
        scopes: String
    ) {
        self.authorizeURL = authorizeURL
        self.state = state
        self.redirectURI = redirectURI
        self.accountID = accountID
        self.integrationID = integrationID
        self.instanceID = instanceID
        self.providerName = providerName
        self.scopes = scopes
    }

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true),
              let rawURL = wire["authorizeUrl"]?.string,
              let url = URL(string: rawURL),
              let state = wire["state"]?.string, !state.isEmpty else {
            return nil
        }
        let integrationID = wire["integrationId"]?.string ?? ""
        let instanceID = wire["instanceId"]?.string ?? "personal"
        self.init(
            authorizeURL: url,
            state: state,
            redirectURI: wire["redirectUri"]?.string ?? Self.defaultRedirectURI,
            accountID: wire["accountId"]?.string ?? "\(integrationID)-\(instanceID)",
            integrationID: integrationID,
            instanceID: instanceID,
            providerName: wire["providerName"]?.string ?? integrationID,
            scopes: wire["scopes"]?.string ?? ""
        )
    }
}

public struct SignetOAuthCompletion: Equatable, Sendable {
    public let accountID: String
    public let integrationID: String
    public let instanceID: String
    public let upstreamID: String
    public let label: String
    public let scopes: String
    public let grantedAgents: [String]

    public init(
        accountID: String,
        integrationID: String,
        instanceID: String,
        upstreamID: String,
        label: String,
        scopes: String,
        grantedAgents: [String]
    ) {
        self.accountID = accountID
        self.integrationID = integrationID
        self.instanceID = instanceID
        self.upstreamID = upstreamID
        self.label = label
        self.scopes = scopes
        self.grantedAgents = grantedAgents
    }

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true),
              let accountID = wire["accountId"]?.string, !accountID.isEmpty else {
            return nil
        }
        let integrationID = wire["integrationId"]?.string ?? ""
        let instanceID = wire["instanceId"]?.string ?? "personal"
        self.init(
            accountID: accountID,
            integrationID: integrationID,
            instanceID: instanceID,
            upstreamID: wire["upstreamId"]?.string ?? "\(integrationID)/\(instanceID)",
            label: wire["label"]?.string ?? accountID,
            scopes: wire["scopes"]?.string ?? "",
            grantedAgents: (wire["grantedAgents"]?.array ?? []).compactMap(\.string)
        )
    }
}

public enum SignetOAuthError: LocalizedError, Equatable, Sendable {
    case unavailable
    case cancelled
    case invalidCallback(String)
    case rejected(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "Agent Signet OAuth onboarding is not available on this host."
        case .cancelled:
            "Sign-in was cancelled."
        case .invalidCallback(let detail):
            detail
        case .rejected(let detail):
            detail
        }
    }
}

public enum SignetOAuthCallbackParser {
    /// Extract and validate `(state, code)` from an OAuth callback URL returned by `ASWebAuthenticationSession`.
    public static func parse(callbackURL: URL, expectedState: String) throws -> (state: String, code: String) {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw SignetOAuthError.invalidCallback("Malformed OAuth callback URL.")
        }
        let items = Dictionary(
            (components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )
        if let err = items["error"], !err.isEmpty {
            let desc = items["error_description"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if err == "access_denied" {
                throw SignetOAuthError.cancelled
            }
            throw SignetOAuthError.rejected(desc?.isEmpty == false ? desc! : "Provider returned OAuth error: \(err)")
        }
        guard let state = items["state"], !state.isEmpty else {
            throw SignetOAuthError.invalidCallback("OAuth callback missing state.")
        }
        guard state == expectedState else {
            throw SignetOAuthError.invalidCallback("OAuth state mismatch. Please restart sign-in.")
        }
        guard let code = items["code"], !code.isEmpty else {
            throw SignetOAuthError.invalidCallback("OAuth callback missing authorization code.")
        }
        return (state, code)
    }
}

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

public struct SignetScopeDescriptor: Equatable, Hashable, Identifiable, Sendable {
    public let raw: String
    public let title: String
    public let symbolName: String
    public let isIdentityOnly: Bool

    public var id: String { raw }

    public init(raw: String, title: String, symbolName: String, isIdentityOnly: Bool = false) {
        self.raw = raw
        self.title = title
        self.symbolName = symbolName
        self.isIdentityOnly = isIdentityOnly
    }
}

public enum SignetScopeCatalog {
    /// Split space- or comma-separated scope strings into unique ordered raw scope tokens.
    public static func parseScopes(_ raw: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for piece in raw.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Normalize equivalent full URL and shorthand scope tokens for coverage matching.
    public static func canonicalScopeKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedGoogle: String
        if trimmed.hasPrefix("https://www.googleapis.com/auth/") {
            strippedGoogle = String(trimmed.dropFirst("https://www.googleapis.com/auth/".count))
        } else {
            strippedGoogle = trimmed
        }
        switch strippedGoogle {
        case "drive", "drive.readonly", "drive.file":
            return strippedGoogle == "drive" ? "google:drive" : "google:\(strippedGoogle)"
        case "documents", "docs":
            return "google:documents"
        case "spreadsheets", "sheets":
            return "google:spreadsheets"
        case "presentations", "slides":
            return "google:presentations"
        case "calendar", "calendar.events", "calendar.readonly":
            return "google:\(strippedGoogle)"
        case "tasks", "tasks.readonly":
            return "google:\(strippedGoogle)"
        case "gmail.modify", "gmail.send", "gmail.readonly", "gmail.compose", "gmail.settings.basic":
            return "google:\(strippedGoogle)"
        case "userinfo.email", "userinfo.profile", "openid", "email", "profile":
            return "identity:\(strippedGoogle)"
        default:
            return strippedGoogle
        }
    }

    public static func describe(_ rawScope: String) -> SignetScopeDescriptor {
        let trimmed = rawScope.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = canonicalScopeKey(trimmed)
        switch key {
        case "google:drive":
            return SignetScopeDescriptor(raw: trimmed, title: "Google Drive", symbolName: "folder")
        case "google:drive.readonly":
            return SignetScopeDescriptor(raw: trimmed, title: "Drive (Read)", symbolName: "folder")
        case "google:drive.file":
            return SignetScopeDescriptor(raw: trimmed, title: "Drive Files", symbolName: "folder")
        case "google:documents":
            return SignetScopeDescriptor(raw: trimmed, title: "Google Docs", symbolName: "doc.text")
        case "google:spreadsheets":
            return SignetScopeDescriptor(raw: trimmed, title: "Google Sheets", symbolName: "tablecells")
        case "google:presentations":
            return SignetScopeDescriptor(raw: trimmed, title: "Google Slides", symbolName: "rectangle.on.rectangle")
        case "google:calendar":
            return SignetScopeDescriptor(raw: trimmed, title: "Google Calendar", symbolName: "calendar")
        case "google:calendar.events":
            return SignetScopeDescriptor(raw: trimmed, title: "Calendar Events", symbolName: "calendar")
        case "google:calendar.readonly":
            return SignetScopeDescriptor(raw: trimmed, title: "Calendar (Read)", symbolName: "calendar")
        case "google:tasks":
            return SignetScopeDescriptor(raw: trimmed, title: "Google Tasks", symbolName: "checkmark.circle")
        case "google:gmail.modify":
            return SignetScopeDescriptor(raw: trimmed, title: "Gmail (Read & Modify)", symbolName: "envelope")
        case "google:gmail.send":
            return SignetScopeDescriptor(raw: trimmed, title: "Gmail (Send)", symbolName: "paperplane")
        case "google:gmail.readonly":
            return SignetScopeDescriptor(raw: trimmed, title: "Gmail (Read)", symbolName: "envelope")
        case "google:gmail.compose":
            return SignetScopeDescriptor(raw: trimmed, title: "Gmail (Compose)", symbolName: "square.and.pencil")
        case "google:gmail.settings.basic":
            return SignetScopeDescriptor(raw: trimmed, title: "Gmail Settings", symbolName: "gearshape")
        case "identity:userinfo.email", "identity:email":
            return SignetScopeDescriptor(raw: trimmed, title: "Account Email", symbolName: "person.crop.circle", isIdentityOnly: true)
        case "identity:userinfo.profile", "identity:profile", "identity:openid":
            return SignetScopeDescriptor(raw: trimmed, title: "Account Profile", symbolName: "person.crop.circle", isIdentityOnly: true)
        case "repo":
            return SignetScopeDescriptor(raw: trimmed, title: "Repositories", symbolName: "chevron.left.forwardslash.chevron.right")
        case "read:user":
            return SignetScopeDescriptor(raw: trimmed, title: "User Profile", symbolName: "person.crop.circle")
        case "channels:read":
            return SignetScopeDescriptor(raw: trimmed, title: "Channels (Read)", symbolName: "number")
        case "chat:write":
            return SignetScopeDescriptor(raw: trimmed, title: "Messages (Send)", symbolName: "bubble.left.and.bubble.right")
        case "users:read":
            return SignetScopeDescriptor(raw: trimmed, title: "Workspace Users", symbolName: "person.2")
        case "read":
            return SignetScopeDescriptor(raw: trimmed, title: "Read", symbolName: "eye")
        case "write":
            return SignetScopeDescriptor(raw: trimmed, title: "Write", symbolName: "pencil")
        default:
            let tail: String
            if let lastSlash = trimmed.lastIndex(of: "/") {
                tail = String(trimmed[trimmed.index(after: lastSlash)...])
            } else {
                tail = trimmed
            }
            let pretty = tail
                .replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: ":", with: " · ")
                .split(separator: " ")
                .map { word in
                    word == "·" ? "·" : word.prefix(1).uppercased() + word.dropFirst()
                }
                .joined(separator: " ")
            return SignetScopeDescriptor(raw: trimmed, title: pretty.isEmpty ? trimmed : pretty, symbolName: "checkmark.shield")
        }
    }

    public static func describe(_ rawScopes: [String]) -> [SignetScopeDescriptor] {
        var seen: Set<String> = []
        var out: [SignetScopeDescriptor] = []
        for raw in rawScopes {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = canonicalScopeKey(trimmed)
            if seen.insert(key).inserted {
                out.append(describe(trimmed))
            }
        }
        return out
    }

    public static func capabilityScopes(from rawScopes: [String]) -> [SignetScopeDescriptor] {
        let described = describe(rawScopes)
        let nonIdentity = described.filter { !$0.isIdentityOnly }
        return nonIdentity.isEmpty ? described : nonIdentity
    }
}

public struct SignetConnectedInstance: Equatable, Hashable, Identifiable, Sendable {
    public let upstreamID: String
    public let integrationID: String
    public let instanceID: String
    public let accountID: String
    public let label: String
    public let transport: String
    public let url: String
    public let authType: String
    public let scopes: [String]
    public let oauthClientKey: String
    public let clientIDPreview: String

    public var id: String { upstreamID.isEmpty ? "\(integrationID)/\(instanceID)" : upstreamID }

    public init(
        upstreamID: String,
        integrationID: String,
        instanceID: String,
        accountID: String,
        label: String,
        transport: String = "http",
        url: String = "",
        authType: String = "",
        scopes: [String] = [],
        oauthClientKey: String = "",
        clientIDPreview: String = ""
    ) {
        self.upstreamID = upstreamID
        self.integrationID = integrationID
        self.instanceID = instanceID
        self.accountID = accountID
        self.label = label
        self.transport = transport
        self.url = url
        self.authType = authType
        self.scopes = scopes
        self.oauthClientKey = oauthClientKey
        self.clientIDPreview = clientIDPreview
    }

    public func effectiveCapabilityScopes(defaultScopes: String = "") -> [SignetScopeDescriptor] {
        if !scopes.isEmpty {
            return SignetScopeCatalog.capabilityScopes(from: scopes)
        }
        let fallback = SignetScopeCatalog.parseScopes(defaultScopes)
        guard !fallback.isEmpty else { return [] }
        return SignetScopeCatalog.capabilityScopes(from: fallback)
    }

    public var hasExplicitScopes: Bool { !scopes.isEmpty }

    init?(wire: JSON) {
        guard let integrationID = wire["integrationId"]?.string, !integrationID.isEmpty else {
            return nil
        }
        let instanceID = wire["instanceId"]?.string ?? "default"
        let upstreamID = wire["upstreamId"]?.string ?? "\(integrationID)/\(instanceID)"
        let rawScopes: [String]
        if let arr = wire["scopes"]?.array {
            rawScopes = arr.compactMap(\.string).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        } else if let str = wire["scopes"]?.string {
            rawScopes = SignetScopeCatalog.parseScopes(str)
        } else {
            rawScopes = []
        }
        self.init(
            upstreamID: upstreamID,
            integrationID: integrationID,
            instanceID: instanceID,
            accountID: wire["accountId"]?.string ?? "",
            label: wire["label"]?.string ?? upstreamID,
            transport: wire["transport"]?.string ?? "http",
            url: wire["url"]?.string ?? "",
            authType: wire["authType"]?.string ?? "",
            scopes: rawScopes,
            oauthClientKey: wire["oauthClientKey"]?.string ?? wire["oauth_client_key"]?.string ?? "",
            clientIDPreview: wire["clientIdPreview"]?.string ?? wire["client_id_preview"]?.string ?? ""
        )
    }
}

public struct SignetOAuthClientChoice: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let source: String
    public let clientIDPreview: String
    public let instanceHint: String

    public init(
        id: String,
        label: String,
        source: String = "",
        clientIDPreview: String = "",
        instanceHint: String = ""
    ) {
        self.id = id
        self.label = label
        self.source = source
        self.clientIDPreview = clientIDPreview
        self.instanceHint = instanceHint
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty else {
            return nil
        }
        self.init(
            id: id,
            label: wire["label"]?.string ?? id,
            source: wire["source"]?.string ?? "",
            clientIDPreview: wire["clientIdPreview"]?.string ?? wire["client_id_preview"]?.string ?? "",
            instanceHint: wire["instanceHint"]?.string ?? wire["instance_hint"]?.string ?? ""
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
    public let availableClients: [SignetOAuthClientChoice]
    public let connectedInstances: [SignetConnectedInstance]

    public var isConnected: Bool { !connectedInstances.isEmpty }

    public var capabilityScopes: [SignetScopeDescriptor] {
        SignetScopeCatalog.capabilityScopes(from: SignetScopeCatalog.parseScopes(defaultScopes))
    }

    /// Resolve the preferred OAuth client for setup or reconnect:
    /// match explicit `clientKey` first, fall back to `instanceHint` matching `instanceID`, then `.first`.
    public func preferredOAuthClient(clientKey: String? = nil, instanceID: String = "") -> SignetOAuthClientChoice? {
        let normalizedKey = clientKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !normalizedKey.isEmpty,
           let byKey = availableClients.first(where: {
               $0.id.caseInsensitiveCompare(normalizedKey) == .orderedSame
           }) {
            return byKey
        }
        let normalizedInstance = instanceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedInstance.isEmpty,
           let byHint = availableClients.first(where: {
               !$0.instanceHint.isEmpty && $0.instanceHint.lowercased() == normalizedInstance
           }) {
            return byHint
        }
        return availableClients.first
    }

    public init(
        id: String,
        name: String,
        description: String,
        defaultScopes: String,
        configured: Bool,
        credentialSource: String = "",
        availableClients: [SignetOAuthClientChoice] = [],
        connectedInstances: [SignetConnectedInstance] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.defaultScopes = defaultScopes
        self.configured = configured
        self.credentialSource = credentialSource
        self.availableClients = availableClients
        self.connectedInstances = connectedInstances
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty,
              let name = wire["name"]?.string, !name.isEmpty else {
            return nil
        }
        let clients = (wire["availableClients"]?.array ?? wire["available_clients"]?.array ?? [])
            .compactMap(SignetOAuthClientChoice.init(wire:))
        let instances = (wire["connectedInstances"]?.array ?? []).compactMap(SignetConnectedInstance.init(wire:))
        self.init(
            id: id,
            name: name,
            description: wire["description"]?.string ?? "",
            defaultScopes: wire["defaultScopes"]?.string ?? "",
            configured: wire["configured"] == .boolean(true),
            credentialSource: wire["credentialSource"]?.string ?? "",
            availableClients: clients,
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

public enum SignetAuthURLValidator {
    /// Validates that a URL passed to `ASWebAuthenticationSession` is an `https://` URL with a
    /// non-empty host, preventing uncatchable ObjC `NSInvalidArgumentException` crashes on
    /// relative URLs and blocking plaintext `http://` authorization sheets outside ATS.
    public static func isValidHTTPS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return false
        }
        return true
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
        guard wire["ok"] == .boolean(true) else {
            return nil
        }
        let integrationID = wire["integrationId"]?.string ?? ""
        let instanceID = wire["instanceId"]?.string ?? "personal"
        let upstreamID = wire["upstreamId"]?.string ?? "\(integrationID)/\(instanceID)"
        guard !upstreamID.isEmpty else { return nil }
        let accountID = wire["accountId"]?.string ?? ""
        self.init(
            accountID: accountID,
            integrationID: integrationID,
            instanceID: instanceID,
            upstreamID: upstreamID,
            label: wire["label"]?.string ?? upstreamID,
            scopes: wire["scopes"]?.string ?? "",
            grantedAgents: (wire["grantedAgents"]?.array ?? []).compactMap(\.string)
        )
    }
}

public struct SignetCatalogItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let category: String
    public let supportsOAuth: Bool
    public let oauthConfigured: Bool
    public let oauthCredentialSource: String
    public let availableClients: [SignetOAuthClientChoice]
    public let defaultScopes: String
    public let supportsToken: Bool
    public let tokenLabel: String
    public let authType: String
    public let defaultTransport: String
    public let defaultURL: String
    public let connectedInstances: [SignetConnectedInstance]

    public var isConnected: Bool { !connectedInstances.isEmpty }

    public var capabilityScopes: [SignetScopeDescriptor] {
        SignetScopeCatalog.capabilityScopes(from: SignetScopeCatalog.parseScopes(defaultScopes))
    }

    /// Resolve the preferred OAuth client for setup or reconnect:
    /// match explicit `clientKey` first, fall back to `instanceHint` matching `instanceID`, then `.first`.
    public func preferredOAuthClient(clientKey: String? = nil, instanceID: String = "") -> SignetOAuthClientChoice? {
        let normalizedKey = clientKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !normalizedKey.isEmpty,
           let byKey = availableClients.first(where: {
               $0.id.caseInsensitiveCompare(normalizedKey) == .orderedSame
           }) {
            return byKey
        }
        let normalizedInstance = instanceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedInstance.isEmpty,
           let byHint = availableClients.first(where: {
               !$0.instanceHint.isEmpty && $0.instanceHint.lowercased() == normalizedInstance
           }) {
            return byHint
        }
        return availableClients.first
    }

    public init(
        id: String,
        name: String,
        description: String,
        category: String = "integrations",
        supportsOAuth: Bool = false,
        oauthConfigured: Bool = false,
        oauthCredentialSource: String = "",
        availableClients: [SignetOAuthClientChoice] = [],
        defaultScopes: String = "",
        supportsToken: Bool = true,
        tokenLabel: String = "API Key",
        authType: String = "api_key",
        defaultTransport: String = "http",
        defaultURL: String = "",
        connectedInstances: [SignetConnectedInstance] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.supportsOAuth = supportsOAuth
        self.oauthConfigured = oauthConfigured
        self.oauthCredentialSource = oauthCredentialSource
        self.availableClients = availableClients
        self.defaultScopes = defaultScopes
        self.supportsToken = supportsToken
        self.tokenLabel = tokenLabel
        self.authType = authType
        self.defaultTransport = defaultTransport
        self.defaultURL = defaultURL
        self.connectedInstances = connectedInstances
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty,
              let name = wire["name"]?.string, !name.isEmpty else { return nil }
        let clients = (wire["availableClients"]?.array ?? wire["available_clients"]?.array ?? [])
            .compactMap(SignetOAuthClientChoice.init(wire:))
        let instances = (wire["connectedInstances"]?.array ?? []).compactMap(SignetConnectedInstance.init(wire:))
        self.init(
            id: id,
            name: name,
            description: wire["description"]?.string ?? "",
            category: wire["category"]?.string ?? "integrations",
            supportsOAuth: wire["supportsOAuth"] == .boolean(true),
            oauthConfigured: wire["oauthConfigured"] == .boolean(true),
            oauthCredentialSource: wire["oauthCredentialSource"]?.string ?? "",
            availableClients: clients,
            defaultScopes: wire["defaultScopes"]?.string ?? "",
            supportsToken: wire["supportsToken"] == .boolean(true),
            tokenLabel: wire["tokenLabel"]?.string ?? "API Key",
            authType: wire["authType"]?.string ?? "api_key",
            defaultTransport: wire["defaultTransport"]?.string ?? "http",
            defaultURL: wire["defaultUrl"]?.string ?? "",
            connectedInstances: instances
        )
    }
}

public struct SignetAgentGrant: Equatable, Hashable, Sendable {
    public let integration: String
    public let instance: String

    public var upstreamID: String { "\(integration)/\(instance)" }

    public init(integration: String, instance: String = "*") {
        self.integration = integration
        self.instance = instance
    }

    init?(wire: JSON) {
        guard let integ = wire["integration"]?.string, !integ.isEmpty else { return nil }
        self.init(integration: integ, instance: wire["instance"]?.string ?? "*")
    }

    var wireJSON: JSON {
        ["integration": .string(integration), "instance": .string(instance)]
    }
}

public struct SignetAgentRecord: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let grants: [SignetAgentGrant]
    public let escalationMode: String
    public let enforceLease: Bool
    public let revoked: Bool

    public init(
        id: String,
        name: String,
        description: String = "",
        grants: [SignetAgentGrant] = [],
        escalationMode: String = "conversational_deny",
        enforceLease: Bool = true,
        revoked: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.grants = grants
        self.escalationMode = escalationMode
        self.enforceLease = enforceLease
        self.revoked = revoked
    }

    public func hasGrant(integration: String, instance: String) -> Bool {
        grants.contains { g in
            (g.integration == "*" || g.integration == integration) &&
                (g.instance == "*" || g.instance == instance)
        }
    }

    public var hasWildcardAll: Bool {
        grants.contains { $0.integration == "*" && $0.instance == "*" }
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty else { return nil }
        let grants = (wire["grants"]?.array ?? []).compactMap(SignetAgentGrant.init(wire:))
        self.init(
            id: id,
            name: wire["name"]?.string ?? id,
            description: wire["description"]?.string ?? "",
            grants: grants,
            escalationMode: wire["escalationMode"]?.string ?? "conversational_deny",
            enforceLease: wire["enforceLease"] != .boolean(false),
            revoked: wire["revoked"] == .boolean(true)
        )
    }
}

public struct SignetCreatedAgent: Equatable, Sendable {
    public let agent: SignetAgentRecord
    public let token: String

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true),
              let agentJSON = wire["agent"],
              let agent = SignetAgentRecord(wire: agentJSON) else { return nil }
        self.agent = agent
        self.token = wire["token"]?.string ?? ""
    }
}

public struct SignetJudgeProviderOption: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let available: Bool
    public let defaultModel: String

    public init(id: String, name: String, available: Bool = true, defaultModel: String = "") {
        self.id = id
        self.name = name
        self.available = available
        self.defaultModel = defaultModel
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty else { return nil }
        self.init(
            id: id,
            name: wire["name"]?.string ?? id,
            available: wire["available"] != .boolean(false),
            defaultModel: wire["defaultModel"]?.string ?? ""
        )
    }
}

public struct SignetJudgeConfig: Equatable, Sendable {
    public let provider: String
    public let model: String
    public let baseURL: String
    public let timeoutSeconds: Double
    public let availableProviders: [SignetJudgeProviderOption]

    public init(
        provider: String,
        model: String,
        baseURL: String = "",
        timeoutSeconds: Double = 15,
        availableProviders: [SignetJudgeProviderOption] = []
    ) {
        self.provider = provider
        self.model = model
        self.baseURL = baseURL
        self.timeoutSeconds = timeoutSeconds
        self.availableProviders = availableProviders
    }

    private static func doubleValue(_ value: JSON?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .number(let n): return n
        case .integer(let i): return Double(i)
        default: return nil
        }
    }

    init(wire: JSON) {
        let providers = (wire["availableProviders"]?.array ?? []).compactMap(SignetJudgeProviderOption.init(wire:))
        self.init(
            provider: wire["provider"]?.string ?? "",
            model: wire["model"]?.string ?? "",
            baseURL: wire["baseUrl"]?.string ?? "",
            timeoutSeconds: Self.doubleValue(wire["timeoutSeconds"]) ?? 15,
            availableProviders: providers
        )
    }
}

public struct SignetJudgeTestResult: Equatable, Sendable {
    public let latencyMs: Int
    public let decision: String
    public let confidence: Double
    public let reason: String
    public let provider: String
    public let model: String

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true) else { return nil }
        self.latencyMs = wire["latencyMs"]?.integer ?? 0
        self.decision = wire["decision"]?.string ?? ""
        if case .number(let n) = wire["confidence"] {
            self.confidence = n
        } else if case .integer(let i) = wire["confidence"] {
            self.confidence = Double(i)
        } else {
            self.confidence = 0
        }
        self.reason = wire["reason"]?.string ?? ""
        self.provider = wire["provider"]?.string ?? ""
        self.model = wire["model"]?.string ?? ""
    }
}

public struct SignetEscalationRecord: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let agentID: String
    public let toolURI: String
    public let reason: String
    public let status: String
    public let createdAt: Double

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty else { return nil }
        self.id = id
        self.agentID = wire["agentId"]?.string ?? ""
        self.toolURI = wire["toolUri"]?.string ?? ""
        self.reason = wire["reason"]?.string ?? ""
        self.status = wire["status"]?.string ?? "pending"
        if case .number(let n) = wire["createdAt"] {
            self.createdAt = n
        } else if case .integer(let i) = wire["createdAt"] {
            self.createdAt = Double(i)
        } else {
            self.createdAt = 0
        }
    }
}

public struct SignetAuditRecord: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let agentID: String
    public let action: String
    public let target: String
    public let decision: String
    public let reason: String
    public let createdAt: Double

    init?(wire: JSON) {
        let rawID = wire["id"]?.string ?? ""
        let target = wire["target"]?.string ?? ""
        let createdAt: Double
        if case .number(let n) = wire["createdAt"] {
            createdAt = n
        } else if case .integer(let i) = wire["createdAt"] {
            createdAt = Double(i)
        } else {
            createdAt = 0
        }
        self.id = rawID.isEmpty ? "\(target)-\(createdAt)" : rawID
        self.agentID = wire["agentId"]?.string ?? ""
        self.action = wire["action"]?.string ?? ""
        self.target = target
        self.decision = wire["decision"]?.string ?? ""
        self.reason = wire["reason"]?.string ?? ""
        self.createdAt = createdAt
    }
}

public struct SignetOverview: Equatable, Sendable {
    public let hubOnline: Bool
    public let redirectURI: String
    public let catalog: [SignetCatalogItem]
    public let providers: [SignetOAuthProvider]
    public let accounts: [SignetConnectedAccount]
    public let upstreams: [SignetConnectedInstance]
    public let agents: [SignetAgentRecord]
    public let cronMandates: [SignetCronMandateRecord]
    public let ownerKeys: SignetOwnerKeysState
    public let judge: SignetJudgeConfig
    public let escalations: [SignetEscalationRecord]
    public let audit: [SignetAuditRecord]

    public func cronMandates(forAgentID agentID: String) -> [SignetCronMandateRecord] {
        cronMandates.filter { $0.agentID == agentID }
    }

    public func cronMandate(forJobID jobID: String, agentID: String? = nil) -> SignetCronMandateRecord? {
        cronMandates.first { mandate in
            mandate.jobID == jobID && (agentID == nil || agentID!.isEmpty || mandate.agentID == agentID)
        }
    }

    /// Resolve the best matching Signet agent ID for a Riptide agent slug/name when omitted by an agent card.
    public func resolveAgentID(preferred: String? = nil, workspaceAgentName: String? = nil, workspaceAgentID: String? = nil) -> String? {
        if let preferred, !preferred.isEmpty {
            if let exact = agents.first(where: { $0.id == preferred }) { return exact.id }
            return preferred
        }
        let needles = [workspaceAgentID, workspaceAgentName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for needle in needles {
            if let exact = agents.first(where: { $0.id.lowercased() == needle || $0.name.lowercased() == needle }) {
                return exact.id
            }
            let norm = needle.replacingOccurrences(of: " ", with: "-")
            if let partial = agents.first(where: {
                let idLow = $0.id.lowercased()
                let nameLow = $0.name.lowercased()
                return idLow.contains(norm) || norm.contains(idLow) || nameLow.contains(needle) || needle.contains(nameLow)
            }) {
                return partial.id
            }
        }
        return agents.first(where: { !$0.revoked })?.id ?? agents.first?.id
    }

    public func catalogItem(id: String) -> SignetCatalogItem? {
        catalog.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    public func connectedInstance(integrationID: String, instanceID: String) -> SignetConnectedInstance? {
        upstreams.first {
            $0.integrationID.caseInsensitiveCompare(integrationID) == .orderedSame &&
                $0.instanceID.caseInsensitiveCompare(instanceID) == .orderedSame
        }
    }

    /// Returns connected upstreams from another integration (e.g. `google-workspace/personal`)
    /// whose scopes already cover every non-identity scope requested by `item` (e.g. `google-drive`).
    public func coveringUpstreams(for item: SignetCatalogItem) -> [SignetConnectedInstance] {
        guard !item.isConnected else { return [] }
        let requiredKeys = Set(
            SignetScopeCatalog.parseScopes(item.defaultScopes)
                .map(SignetScopeCatalog.canonicalScopeKey)
                .filter { !$0.hasPrefix("identity:") }
        )
        guard !requiredKeys.isEmpty else { return [] }
        return upstreams.filter { upstream in
            guard upstream.integrationID.caseInsensitiveCompare(item.id) != .orderedSame else {
                return false
            }
            let fallbackDefaults = catalogItem(id: upstream.integrationID)?.defaultScopes ?? ""
            let grantedRaw = upstream.scopes.isEmpty
                ? SignetScopeCatalog.parseScopes(fallbackDefaults)
                : upstream.scopes
            let grantedKeys = Set(grantedRaw.map(SignetScopeCatalog.canonicalScopeKey))
            return requiredKeys.isSubset(of: grantedKeys)
        }
    }

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true) else { return nil }
        self.hubOnline = wire["hubOnline"] != .boolean(false)
        let rawRedirect = wire["redirectUri"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.redirectURI = rawRedirect.isEmpty ? SignetOAuthStart.defaultRedirectURI : rawRedirect
        self.catalog = (wire["catalog"]?.array ?? []).compactMap(SignetCatalogItem.init(wire:))
        self.providers = (wire["providers"]?.array ?? []).compactMap(SignetOAuthProvider.init(wire:))
        self.accounts = (wire["accounts"]?.array ?? []).compactMap(SignetConnectedAccount.init(wire:))
        self.upstreams = (wire["upstreams"]?.array ?? []).compactMap(SignetConnectedInstance.init(wire:))
        self.agents = (wire["agents"]?.array ?? []).compactMap(SignetAgentRecord.init(wire:))
        self.cronMandates = (wire["cronMandates"]?.array ?? wire["cron_mandates"]?.array ?? [])
            .compactMap(SignetCronMandateRecord.init(wire:))
        self.ownerKeys = (wire["ownerKeys"] ?? wire["owner_keys"]).map(SignetOwnerKeysState.init(wire:)) ?? .empty
        self.judge = wire["judge"].map(SignetJudgeConfig.init(wire:)) ?? SignetJudgeConfig(provider: "", model: "")
        self.escalations = (wire["escalations"]?.array ?? []).compactMap(SignetEscalationRecord.init(wire:))
        self.audit = (wire["audit"]?.array ?? []).compactMap(SignetAuditRecord.init(wire:))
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

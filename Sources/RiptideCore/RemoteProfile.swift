import Foundation

public enum RemoteKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case hermes, openClaw, retiredCodex, devinCLI, grokBuild, acp

    public enum ChatProtocol: Sendable {
        case codexAppServer, acpV1
    }

    public var id: Self { self }

    public var name: String {
        switch self {
        case .retiredCodex: "Retired Codex"
        case .openClaw: "OpenClaw"
        case .hermes: "Hermes"
        case .devinCLI: "Devin CLI"
        case .grokBuild: "Grok Build"
        case .acp: "ACP-compatible agent"
        }
    }

    public var chatProtocol: ChatProtocol { self == .retiredCodex ? .codexAppServer : .acpV1 }
    public var usesGenericACP: Bool { chatProtocol == .acpV1 && self != .hermes && self != .openClaw }
    public var supportsNativeVoicePairing: Bool { self == .hermes || self == .openClaw }

    /// Compatibility sentinel for persisted pairings and source clients built before direct Codex retirement.
    public static let codex: RemoteKind = .retiredCodex

    public static var allCases: [RemoteKind] { [.hermes, .openClaw, .devinCLI, .grokBuild, .acp] }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let kind = raw == "codex" ? .retiredCodex : RemoteKind(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown remote kind")
        }
        self = kind
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct RemoteProfile: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let kind: RemoteKind
    public private(set) var name: String
    public private(set) var activityTitle: String?
    public let address: String
    public let workspace: String
    public let mainSessionID: String?
    public let sshHostFingerprint: String?
    public private(set) var senderName: String?
    public private(set) var accountFingerprint: String?
    public let codexHostID: UUID?
    public let codexProjectID: String?

    public init?(kind: RemoteKind, name: String, address: String, workspace: String, mainSessionID: String?,
                 sshHostFingerprint: String? = nil, senderName: String? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let workspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        let mainSessionID = mainSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80,
              workspace.hasPrefix("/"), workspace.utf8.count <= 4_096,
              !workspace.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              kind.chatProtocol == .codexAppServer || mainSessionID?.isEmpty == false else { return nil }
        if let sshHostFingerprint {
            guard let endpoint = RemotePairingFields.sshEndpoint(address), let pin = SSHHostPin(sshHostFingerprint) else { return nil }
            self.address = endpoint.url.absoluteString
            self.sshHostFingerprint = pin.fingerprint
        } else {
            guard let url = Self.secureURL(address) else { return nil }
            self.address = url.absoluteString
            self.sshHostFingerprint = nil
        }
        id = UUID()
        self.kind = kind
        self.name = name
        self.activityTitle = nil
        self.workspace = workspace
        self.mainSessionID = kind.chatProtocol == .acpV1 ? mainSessionID : nil
        self.senderName = SenderAttribution.validName(senderName)
        codexHostID = nil
        codexProjectID = nil
    }

    public init(id: UUID = UUID(), host: CodexRemoteHost, project: CodexProject) {
        self.id = id
        kind = .retiredCodex
        name = project.name
        activityTitle = nil
        address = host.address
        workspace = project.roots.first ?? ""
        mainSessionID = nil
        sshHostFingerprint = host.sshHostFingerprint
        senderName = nil
        accountFingerprint = host.accountFingerprint
        codexHostID = host.id
        codexProjectID = project.id
    }

    public mutating func updateDisplayName(_ proposed: String) {
        if let name = Self.validDisplayName(proposed) { self.name = name }
    }

    public mutating func updateActivityTitle(_ proposed: String) {
        if let title = Self.validActivityTitle(proposed) { self.activityTitle = title }
    }

    public mutating func updateSenderName(_ proposed: String?) {
        senderName = SenderAttribution.validName(proposed)
    }

    static func validDisplayName(_ proposed: String) -> String? {
        RemotePairingFields.validDisplayName(proposed)
    }

    public static func validActivityTitle(_ proposed: String) -> String? {
        RemotePairingFields.validActivityTitle(proposed)
    }

    public mutating func bindCodexAccount(_ fingerprint: String) {
        guard kind.chatProtocol == .codexAppServer else { return }
        accountFingerprint = fingerprint
    }

    public static func secureURL(_ address: String) -> URL? {
        RemotePairingFields.secureURL(address)
    }

    public static func validBearer(_ value: String) -> Bool {
        RemotePairingFields.validBearer(value)
    }

    public var sshHostKey: SSHHostKey? {
        guard let sshHostFingerprint,
              let endpoint = RemotePairingFields.sshEndpoint(address),
              let pin = SSHHostPin(sshHostFingerprint) else { return nil }
        return SSHHostKey(
            host: endpoint.host,
            port: endpoint.port,
            username: endpoint.username,
            fingerprint: pin.fingerprint
        )
    }

    public func prepareSSHHost(credential: String, hostPool: SSHHostPool = .shared) async -> Bool {
        guard let hostKey = sshHostKey,
              let identity = SSHDeviceIdentity(privateCredential: credential) else { return false }
        return await hostPool.prepareHost(for: hostKey, identity: identity)
    }

    public func probeOrReplaceSSHHost(
        credential: String,
        replacementDelay: Duration = .milliseconds(150),
        probeTimeout: Duration = .milliseconds(1500),
        hostPool: SSHHostPool = .shared
    ) async -> HostWakeupResult {
        guard let hostKey = sshHostKey,
              let identity = SSHDeviceIdentity(privateCredential: credential) else { return .failed }
        return await hostPool.probeOrReplaceHost(
            for: hostKey,
            using: identity,
            replacementDelay: replacementDelay,
            probeTimeout: probeTimeout
        )
    }

    public func makeACPClient(credential: String,
                              hostPool: SSHHostPool = .shared,
                              onDisplayName: (@MainActor @Sendable (String) -> Void)? = nil,
                              onActivityTitle: (@MainActor @Sendable (String) -> Void)? = nil,
                              onProfilePhoto: (@MainActor @Sendable (UUID, Data) async -> Void)? = nil,
                              onSenderIdentity: (@MainActor @Sendable (String?) -> Void)? = nil) -> ACPClient? {
        guard kind.chatProtocol == .acpV1, mainSessionID != nil else { return nil }
        if sshHostFingerprint != nil {
            guard let hostKey = sshHostKey,
                  let identity = SSHDeviceIdentity(privateCredential: credential) else { return nil }
            let transport = hostPool.channelTransport(
                hostKey: hostKey,
                profileID: id.uuidString,
                workspace: workspace,
                identity: identity
            )
            return ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: kind == .hermes,
                             usesLegacyRiptideExtensions: !kind.usesGenericACP,
                             onDisplayName: onDisplayName, onActivityTitle: onActivityTitle,
                             onProfilePhoto: onProfilePhoto, onSenderIdentity: onSenderIdentity)
        }
        guard let url = Self.secureURL(address), Self.validBearer(credential) else { return nil }
        let transport = RemoteWebSocketTransport(url: url, bearer: credential, maximumMessageSize: 2 * 1024 * 1024)
        return ACPClient(transport: transport,
                         usesLegacyRiptideExtensions: !kind.usesGenericACP,
                         onDisplayName: onDisplayName, onActivityTitle: onActivityTitle,
                         onProfilePhoto: onProfilePhoto, onSenderIdentity: onSenderIdentity)
    }

    public func makeACPDictation(credential: String) -> CodexDictation? {
        guard kind.chatProtocol == .acpV1 else { return nil }
        if sshHostFingerprint != nil {
            return CodexDictation {
                guard let transport = sshTransport(credential: credential, command: "riptide-dictation") else {
                    throw CodexDictationError.unavailable
                }
                return transport
            }
        }
        guard let url = Self.secureURL(address), Self.validBearer(credential) else { return nil }
        return .webSocket(at: url, bearer: credential)
    }

    public func makeAntigravityDictation(credential: String, sessionID: String) -> AntigravityDictation? {
        guard kind == .hermes, sshHostFingerprint != nil else { return nil }
        return AntigravityDictation(sessionID: sessionID) {
            guard let transport = sshTransport(credential: credential, command: "riptide-antigravity-dictation") else {
                throw AntigravityDictation.Failure.disabled
            }
            return transport
        }
    }

    public var canUseSSHTalk: Bool { kind == .hermes && sshHostFingerprint != nil }

    public func hermesSubscriptionVoices(credential: String) async throws -> [String] {
        try await voiceCatalog(for: .codex, credential: credential).voices
    }

    public func voiceCatalog(for harness: VoiceHarness, credential: String) async throws -> VoiceRouteCatalog {
        guard let talk = makeSSHTalk(for: harness, credential: credential) else {
            throw harness == .antigravity ? NativeVoiceError.antigravityCallUnavailable : NativeVoiceError.sshTalkUnavailable
        }
        return try await talk.voiceCatalog()
    }

    public func makeSSHTalk(for harness: VoiceHarness, credential: String) -> (any HermesTalkCalling)? {
        switch harness {
        case .codex: makeHermesSSHTalk(credential: credential)
        case .antigravity: makeAntigravitySSHTalk(credential: credential)
        }
    }

    public func makeHermesSSHTalk(credential: String) -> (any HermesTalkCalling)? {
        guard canUseSSHTalk, SSHDeviceIdentity(privateCredential: credential) != nil else { return nil }
        return HermesSSHTalk {
            sshTransport(credential: credential, command: "riptide-hermes-talk")
        }
    }

    public func makeAntigravitySSHTalk(credential: String) -> (any HermesTalkCalling)? {
        guard canUseSSHTalk, SSHDeviceIdentity(privateCredential: credential) != nil else { return nil }
        return HermesSSHTalk {
            sshTransport(credential: credential, command: "riptide-antigravity-talk")
        }
    }

    public var canOpenHermesGroups: Bool { kind == .hermes && sshHostFingerprint != nil }

    public func makeHermesGroups(credential: String) -> HermesGroupsClient? {
        guard canOpenHermesGroups else { return nil }
        return HermesGroupsClient(transport: {
            sshTransport(credential: credential, command: "riptide-hermes-groups")
        })
    }

    public var canOpenHermesScreen: Bool { kind == .hermes && sshHostFingerprint != nil }

    public func makeHermesScreenTransport(credential: String) -> (any JSONMessageTransport)? {
        guard canOpenHermesScreen else { return nil }
        return sshTransport(credential: credential, command: "riptide-hermes-screen")
    }

    public func makeVPSBrowserTunnel(credential: String) -> VPSBrowserTunnel? {
        guard canOpenHermesScreen,
              let sshHostFingerprint,
              let endpoint = RemotePairingFields.sshEndpoint(address),
              let pin = SSHHostPin(sshHostFingerprint),
              let identity = SSHDeviceIdentity(privateCredential: credential) else { return nil }
        return VPSBrowserTunnel(
            host: endpoint.host,
            port: endpoint.port,
            username: endpoint.username,
            identity: identity,
            pin: pin
        )
    }

    public var canOpenTerminal: Bool { kind.chatProtocol == .acpV1 && sshHostFingerprint != nil }

    public func makeTerminalTransport(credential: String) -> (any JSONMessageTransport)? {
        guard canOpenTerminal else { return nil }
        return sshTransport(credential: credential, command: "riptide-terminal")
    }

    public func registerHermesNotifications(credential: String, token: String?, environment: String,
                                            policy: AttentionPolicy, replyPreloadKey: String? = nil,
                                            liveActivityToken: String? = nil) async throws {
        struct Registration: Encodable {
            let id: UUID
            let workspace: String
            let token: String?
            let environment: String
            let policy: AttentionPolicy
            let supportsReplyPreload = true
            let replyPreloadKey: String?
            let liveActivityToken: String?
        }
        struct Request: Encodable {
            let operation = "register"
            let body: Registration
        }
        let body = Registration(id: id, workspace: id.uuidString, token: token, environment: environment,
                                policy: policy, replyPreloadKey: replyPreloadKey,
                                liveActivityToken: liveActivityToken)
        try await updateHermesAttention(credential: credential, request: Request(body: body))
    }

    public func setHermesCallReplyMute(credential: String, call: UUID, chat: WorkspaceChatID, active: Bool) async throws {
        guard chat.workspace == id.uuidString else { throw URLError(.unsupportedURL) }
        struct Request: Encodable {
            let operation = "call-reply-mute"
            let body: CallReplyMute
        }
        let body = CallReplyMute(device: id, call: call, chat: chat, active: active)
        try await updateHermesAttention(credential: credential, request: Request(body: body))
    }

    private struct AttentionUpdateResponse: Decodable { let ok: Bool }

    private func updateHermesAttention(credential: String, request: some Encodable) async throws {
        guard kind == .hermes, let transport = sshTransport(credential: credential, command: "riptide-attention") else {
            throw URLError(.unsupportedURL)
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(16)) } catch { return }
            await transport.close()
        }
        defer {
            deadline.cancel()
            Task { await transport.close() }
        }
        try await transport.send(JSONEncoder().encode(request))
        for try await response in transport.incoming {
            guard try JSONDecoder().decode(AttentionUpdateResponse.self, from: response).ok else { break }
            return
        }
        throw URLError(.cannotConnectToHost)
    }

    func notificationReply(_ locator: NotificationReplyLocator, credential: String) async throws -> String {
        guard kind == .hermes, locator.workspace == id,
              let transport = sshTransport(credential: credential, command: "riptide-notification-reply") else {
            throw URLError(.unsupportedURL)
        }
        struct Request: Encodable { let chat: String; let eventID: String }
        struct Response: Decodable { let ok: Bool; let text: String? }
        return try await withTaskCancellationHandler {
            defer { Task { await transport.close() } }
            try await transport.send(JSONEncoder().encode(Request(chat: locator.chat, eventID: locator.eventID)))
            for try await data in transport.incoming {
                let response = try JSONDecoder().decode(Response.self, from: data)
                if response.ok, let text = response.text { return text }
                break
            }
            throw URLError(.resourceUnavailable)
        } onCancel: {
            Task { await transport.close() }
        }
    }

    /// Pair only through this profile's existing SSH endpoint and host-key pin.
    public func authorizeHermesPairing(_ invitation: HermesPairingInvitation, credential: String,
                                       identity: SSHDeviceIdentity) async throws -> RemoteProfile {
        struct Request: Encodable {
            let profile: String
            let publicKey: String
        }
        struct Reply: Decodable {
            let name: String?
            let workspace: String?
            let mainSessionID: String?
            let sender: String?
            let error: String?
        }
        guard kind == .hermes, let sshHostFingerprint,
              let transport = sshTransport(credential: credential, command: "riptide-pair-hermes") else {
            throw HermesPairingError.unavailable
        }
        let deadline = Task {
            do {
                try await Task.sleep(for: .seconds(30))
                await transport.close()
            } catch {}
        }
        defer {
            deadline.cancel()
            Task { await transport.close() }
        }
        try await transport.send(JSONEncoder().encode(Request(profile: invitation.profile, publicKey: identity.publicKey)))
        for try await data in transport.incoming {
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if let error = reply.error { throw HermesPairingError.rejected(error) }
            guard let name = reply.name, let workspace = reply.workspace, let id = reply.mainSessionID,
                  let remote = RemoteProfile(kind: .hermes, name: name, address: address,
                                             workspace: workspace, mainSessionID: id,
                                             sshHostFingerprint: sshHostFingerprint,
                                             senderName: reply.sender) else {
                break
            }
            return remote
        }
        throw HermesPairingError.unavailable
    }

    public func makePrivateFileTransfer(credential: String) -> PrivateFileTransfer? {
        guard kind.chatProtocol == .acpV1, sshHostFingerprint != nil,
              SSHDeviceIdentity(privateCredential: credential) != nil else { return nil }
        return PrivateFileTransfer(destination: name) {
            sshTransport(credential: credential, command: "riptide-private-file")
        }
    }

    private func sshTransport(credential: String, command: String) -> SSHACPTransport? {
        guard let sshHostFingerprint, let endpoint = RemotePairingFields.sshEndpoint(address), let pin = SSHHostPin(sshHostFingerprint),
              let identity = SSHDeviceIdentity(privateCredential: credential) else { return nil }
        return SSHACPTransport(host: endpoint.host, port: endpoint.port, username: endpoint.username,
                               identity: identity, pin: pin, command: command)
    }
}

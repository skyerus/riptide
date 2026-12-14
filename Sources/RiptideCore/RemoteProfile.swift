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
    public private(set) var wsMuxURL: String?
    public private(set) var senderName: String?
    public private(set) var accountFingerprint: String?
    public let codexHostID: UUID?
    public let codexProjectID: String?

    public init?(id: UUID = UUID(), kind: RemoteKind, name: String, address: String, workspace: String, mainSessionID: String?,
                 sshHostFingerprint: String? = nil, wsMuxURL: String? = nil, senderName: String? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let workspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        let mainSessionID = mainSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80,
              workspace.hasPrefix("/"), workspace.utf8.count <= 4_096,
              !workspace.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              kind.chatProtocol == .codexAppServer || mainSessionID?.isEmpty == false else { return nil }
        let validatedWSMux: String?
        if let wsMuxURL {
            guard let parsedWS = SSHHostMultiplexer.validateWSMuxURL(wsMuxURL) else { return nil }
            validatedWSMux = parsedWS.absoluteString
        } else {
            validatedWSMux = nil
        }
        if let sshHostFingerprint {
            guard let endpoint = RemotePairingFields.sshEndpoint(address), let pin = SSHHostPin(sshHostFingerprint) else { return nil }
            self.address = endpoint.url.absoluteString
            self.sshHostFingerprint = pin.fingerprint
            self.wsMuxURL = validatedWSMux
        } else {
            guard let url = Self.secureURL(address) else { return nil }
            self.address = url.absoluteString
            self.sshHostFingerprint = nil
            if let validatedWSMux {
                self.wsMuxURL = validatedWSMux
            } else if kind == .hermes && url.path == "/mux" {
                self.wsMuxURL = url.absoluteString
            } else {
                self.wsMuxURL = nil
            }
        }
        self.id = id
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
        wsMuxURL = nil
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

    public mutating func updateWSMuxURL(_ proposed: String?) {
        wsMuxURL = SSHHostMultiplexer.validateWSMuxURL(proposed)?.absoluteString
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

    public var legacySSHHostKey: SSHHostKey? {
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

    /// Resolves the WSS mux endpoint directly from the profile or the persisted per-host WSS cache.
    public func resolvedWSMuxURL(wsMuxStore: any SSHHostWSMuxStore = UserDefaultsSSHHostWSMuxStore()) -> URL? {
        if let raw = wsMuxURL, let url = SSHHostMultiplexer.validateWSMuxURL(raw) {
            return url
        }
        if sshHostFingerprint == nil, kind == .hermes, let url = Self.secureURL(address), url.path == "/mux" {
            return url
        }
        if let legacy = legacySSHHostKey, let cached = wsMuxStore.url(for: legacy) {
            return cached
        }
        return nil
    }

    /// Whether this profile authenticates with an Ed25519 device key over the Riptide WSS/host mux.
    public var isMuxPaired: Bool {
        wsMuxURL != nil || sshHostFingerprint != nil || (kind == .hermes && Self.secureURL(address)?.path == "/mux")
    }

    /// Canonical shared host key for connection multiplexing.
    /// Prefers pure WSS-only (`SSHHostKey(wsMuxURL:)`) whenever a WSS mux URL is known, avoiding SSH entirely.
    public var sshHostKey: SSHHostKey? {
        if let wsURL = resolvedWSMuxURL() {
            return SSHHostKey(wsMuxURL: wsURL)
        }
        return legacySSHHostKey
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
        if isMuxPaired {
            guard let hostKey = sshHostKey,
                  let identity = SSHDeviceIdentity(privateCredential: credential) else { return nil }
            let transport = hostPool.channelTransport(
                hostKey: hostKey,
                profileID: id.uuidString,
                workspace: workspace,
                identity: identity,
                service: .acp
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

    public func makeACPDictation(credential: String, hostPool: SSHHostPool = .shared) -> CodexDictation? {
        guard kind.chatProtocol == .acpV1 else { return nil }
        if isMuxPaired {
            return CodexDictation {
                guard let transport = muxServiceTransport(credential: credential, service: .dictation, hostPool: hostPool) else {
                    throw CodexDictationError.unavailable
                }
                return transport
            }
        }
        guard let url = Self.secureURL(address), Self.validBearer(credential) else { return nil }
        return .webSocket(at: url, bearer: credential)
    }

    public func makeAntigravityDictation(credential: String, sessionID: String, hostPool: SSHHostPool = .shared) -> AntigravityDictation? {
        guard kind == .hermes, isMuxPaired else { return nil }
        return AntigravityDictation(sessionID: sessionID) {
            guard let transport = muxServiceTransport(credential: credential, service: .antigravityDictation, hostPool: hostPool) else {
                throw AntigravityDictation.Failure.disabled
            }
            return transport
        }
    }

    public var canUseSSHTalk: Bool { kind == .hermes && isMuxPaired }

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

    public func makeHermesSSHTalk(credential: String, hostPool: SSHHostPool = .shared) -> (any HermesTalkCalling)? {
        guard canUseSSHTalk, SSHDeviceIdentity(privateCredential: credential) != nil else { return nil }
        return HermesSSHTalk {
            muxServiceTransport(credential: credential, service: .hermesTalk, hostPool: hostPool)
        }
    }

    public func makeAntigravitySSHTalk(credential: String, hostPool: SSHHostPool = .shared) -> (any HermesTalkCalling)? {
        guard canUseSSHTalk, SSHDeviceIdentity(privateCredential: credential) != nil else { return nil }
        return HermesSSHTalk {
            muxServiceTransport(credential: credential, service: .antigravityTalk, hostPool: hostPool)
        }
    }

    public var canOpenHermesGroups: Bool { kind == .hermes && isMuxPaired }

    public func makeHermesGroups(credential: String, hostPool: SSHHostPool = .shared) -> HermesGroupsClient? {
        guard canOpenHermesGroups else { return nil }
        return HermesGroupsClient(transport: {
            muxServiceTransport(credential: credential, service: .hermesGroups, hostPool: hostPool)
        })
    }

    public var canOpenHermesScreen: Bool { kind == .hermes && isMuxPaired }

    public func makeHermesScreenTransport(credential: String, hostPool: SSHHostPool = .shared) -> (any JSONMessageTransport)? {
        guard canOpenHermesScreen else { return nil }
        return muxServiceTransport(credential: credential, service: .screen, hostPool: hostPool)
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

    public var canOpenTerminal: Bool { kind.chatProtocol == .acpV1 && isMuxPaired }

    public func makeTerminalTransport(credential: String, hostPool: SSHHostPool = .shared) -> (any JSONMessageTransport)? {
        guard canOpenTerminal else { return nil }
        return muxServiceTransport(credential: credential, service: .terminal, hostPool: hostPool)
    }

    public func registerHermesNotifications(credential: String, token: String?, environment: String,
                                            policy: AttentionPolicy, replyPreloadKey: String? = nil,
                                            liveActivityToken: String? = nil,
                                            hostPool: SSHHostPool = .shared) async throws {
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
        try await updateHermesAttention(credential: credential, request: Request(body: body), hostPool: hostPool)
    }

    public func setHermesCallReplyMute(credential: String, call: UUID, chat: WorkspaceChatID, active: Bool,
                                       hostPool: SSHHostPool = .shared) async throws {
        guard chat.workspace == id.uuidString else { throw URLError(.unsupportedURL) }
        struct Request: Encodable {
            let operation = "call-reply-mute"
            let body: CallReplyMute
        }
        let body = CallReplyMute(device: id, call: call, chat: chat, active: active)
        try await updateHermesAttention(credential: credential, request: Request(body: body), hostPool: hostPool)
    }

    private struct AttentionUpdateResponse: Decodable { let ok: Bool }

    private func updateHermesAttention(credential: String, request: some Encodable, hostPool: SSHHostPool = .shared) async throws {
        guard kind == .hermes,
              let transport = muxServiceTransport(credential: credential, service: .attention, hostPool: hostPool) else {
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

    func notificationReply(_ locator: NotificationReplyLocator, credential: String,
                           hostPool: SSHHostPool? = nil) async throws -> String {
        guard kind == .hermes, locator.workspace == id,
              let identity = SSHDeviceIdentity(privateCredential: credential) else {
            throw URLError(.unsupportedURL)
        }
        let transport: any JSONMessageTransport
        let ephemeralMux: SSHHostMultiplexer?
        if let hostPool, let hostKey = sshHostKey {
            ephemeralMux = nil
            transport = hostPool.channelTransport(
                hostKey: hostKey,
                profileID: "notif-\(id.uuidString)",
                workspace: workspace,
                identity: identity,
                service: .notificationReply
            )
        } else if let wsURL = resolvedWSMuxURL() {
            // NotificationService runs in a short-lived extension process: dial WSS mux directly.
            let mux = SSHHostMultiplexer(hostKey: SSHHostKey(wsMuxURL: wsURL), wsMuxStore: nil)
            ephemeralMux = mux
            transport = try await mux.openChannel(
                profileID: "notif-\(id.uuidString)",
                workspace: workspace,
                identity: identity,
                service: .notificationReply
            )
        } else if let legacy = sshTransport(credential: credential, command: "riptide-notification-reply") {
            ephemeralMux = nil
            transport = legacy
        } else {
            throw URLError(.unsupportedURL)
        }
        struct Request: Encodable { let chat: String; let eventID: String }
        struct Response: Decodable { let ok: Bool; let text: String? }
        return try await withTaskCancellationHandler {
            defer {
                Task {
                    await transport.close()
                    await ephemeralMux?.disconnect()
                }
            }
            try await transport.send(JSONEncoder().encode(Request(chat: locator.chat, eventID: locator.eventID)))
            for try await data in transport.incoming {
                let response = try JSONDecoder().decode(Response.self, from: data)
                if response.ok, let text = response.text { return text }
                break
            }
            throw URLError(.resourceUnavailable)
        } onCancel: {
            Task {
                await transport.close()
                await ephemeralMux?.disconnect()
            }
        }
    }

    /// Pair additional Hermes profiles through this profile's existing WSS mux (or legacy SSH) host.
    public func authorizeHermesPairing(_ invitation: HermesPairingInvitation, credential: String,
                                       identity: SSHDeviceIdentity,
                                       hostPool: SSHHostPool = .shared) async throws -> RemoteProfile {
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
        guard kind == .hermes, isMuxPaired,
              let transport = muxServiceTransport(credential: credential, service: .pairHermes, hostPool: hostPool) else {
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
                                             wsMuxURL: resolvedWSMuxURL()?.absoluteString,
                                             senderName: reply.sender) else {
                break
            }
            return remote
        }
        throw HermesPairingError.unavailable
    }

    public func makePrivateFileTransfer(credential: String, hostPool: SSHHostPool = .shared) -> PrivateFileTransfer? {
        guard kind.chatProtocol == .acpV1, isMuxPaired,
              SSHDeviceIdentity(privateCredential: credential) != nil else { return nil }
        return PrivateFileTransfer(destination: name) {
            muxServiceTransport(credential: credential, service: .privateFile, hostPool: hostPool)
        }
    }

    private func muxServiceTransport(
        credential: String,
        service: MuxService,
        hostPool: SSHHostPool
    ) -> (any JSONMessageTransport)? {
        guard let hostKey = sshHostKey,
              let identity = SSHDeviceIdentity(privateCredential: credential) else { return nil }
        return hostPool.channelTransport(
            hostKey: hostKey,
            profileID: "\(id.uuidString):\(service.rawValue)",
            workspace: workspace,
            identity: identity,
            service: service
        )
    }

    private func sshTransport(credential: String, command: String) -> SSHACPTransport? {
        guard let sshHostFingerprint, let endpoint = RemotePairingFields.sshEndpoint(address), let pin = SSHHostPin(sshHostFingerprint),
              let identity = SSHDeviceIdentity(privateCredential: credential) else { return nil }
        return SSHACPTransport(host: endpoint.host, port: endpoint.port, username: endpoint.username,
                               identity: identity, pin: pin, command: command)
    }
}

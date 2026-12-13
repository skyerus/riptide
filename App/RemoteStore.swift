import Foundation
import Observation
import RiptideCore
import Security

@MainActor
@Observable
final class RemoteStore {
    private(set) var profiles: [RemoteProfile]
    private(set) var codexHosts: [CodexRemoteHost]
    private var voices: [UUID: NativeVoiceProfile]
    private let defaults: UserDefaults
    private let metadataKey = "riptide.remote-pairings.v2"
    private let legacyMetadataKey = "riptide.remote-profiles.v1"
    private struct Pairings: Codable {
        let profiles: [RemoteProfile]
        let codexHosts: [CodexRemoteHost]
    }
    private let voiceKey = "riptide.native-voice-profiles.v1"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let stored = defaults.data(forKey: metadataKey)
            .flatMap { try? JSONDecoder().decode(Pairings.self, from: $0) }
        let loadedProfiles = stored?.profiles ?? defaults.data(forKey: legacyMetadataKey)
            .flatMap { try? JSONDecoder().decode([RemoteProfile].self, from: $0) } ?? []
        var migrated = loadedProfiles.filter { $0.kind != .retiredCodex }
        let wsStore = UserDefaultsSSHHostWSMuxStore(defaults: defaults)
        var migratedWSMux = false
        for index in migrated.indices {
            if migrated[index].wsMuxURL == nil, let resolved = migrated[index].resolvedWSMuxURL(wsMuxStore: wsStore) {
                migrated[index].updateWSMuxURL(resolved.absoluteString)
                migratedWSMux = true
            }
        }
        profiles = migrated
        codexHosts = []
        voices = defaults.data(forKey: voiceKey)
            .flatMap { try? JSONDecoder().decode([UUID: NativeVoiceProfile].self, from: $0) } ?? [:]
        if profiles.count != loadedProfiles.count || !(stored?.codexHosts ?? []).isEmpty || migratedWSMux {
            try? savePairings(profiles, [])
        }
    }

    func pair(_ profile: RemoteProfile, credential: String) async throws {
        guard let mainSessionID = profile.mainSessionID,
              let client = profile.makeACPClient(credential: credential) else { throw PairingFailure.invalid }
        var pairedProfile = profile
        do {
            if profile.kind.usesGenericACP {
                try await client.validatePairing(sessionID: mainSessionID, cwd: profile.workspace)
            } else {
                let chats = try await client.sessions()
                guard chats.contains(where: { $0.id == mainSessionID && $0.cwd == profile.workspace }) else {
                    throw PairingFailure.mainNotFound
                }
                guard try await client.canLoadSessions() else { throw ACPError.historyUnavailable }
            }
            if let advertisedSender = try? await client.advertisedSender() {
                pairedProfile.updateSenderName(advertisedSender)
            }
            await client.close()
        } catch {
            await client.close()
            throw error
        }
        try Task.checkCancellation()
        let metadata = try encodePairings(profiles + [pairedProfile], codexHosts)
        try KeychainToken.save(credential, for: pairedProfile.id)
        defaults.set(metadata, forKey: metadataKey)
        profiles.append(pairedProfile)
    }

    func updateDisplayName(_ name: String, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateDisplayName(name)
        guard updated[index].name != profiles[index].name, let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
    }

    func updateActivityTitle(_ title: String, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateActivityTitle(title)
        guard updated[index].activityTitle != profiles[index].activityTitle,
              let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
    }

    func updateSenderName(_ sender: String?, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateSenderName(sender)
        guard updated[index].senderName != profiles[index].senderName,
              let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
    }

    func updateWSMuxURL(_ url: String?, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateWSMuxURL(url)
        guard updated[index].wsMuxURL != profiles[index].wsMuxURL,
              let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
    }

    func bearer(for profile: RemoteProfile) -> String? {
        guard profile.kind != .retiredCodex else { return nil }
        return KeychainToken.read(profile.id)
    }

    var codexConnections: [CodexProjectConnection] {
        let hostIDs = Set(codexHosts.map(\.id))
        return codexHosts.map(CodexProjectConnection.paired) + profiles.filter {
            $0.kind == .retiredCodex && $0.codexHostID == nil && !hostIDs.contains($0.id)
        }.map(CodexProjectConnection.legacy)
    }

    func projectEndpoint(for connection: CodexProjectConnection,
                         verifiedFingerprint: String? = nil) throws -> CodexProjectEndpoint {
        guard let current = codexConnections.first(where: { $0.id == connection.id }),
              verifiedFingerprint == nil || current.accountFingerprint == nil || current.accountFingerprint == verifiedFingerprint,
              let bearer = KeychainToken.read(current.id),
              let endpoint = projectEndpoint(address: current.address, bearer: bearer,
                                             accountFingerprint: verifiedFingerprint ?? current.accountFingerprint,
                                             sshHostFingerprint: current.sshHostFingerprint) else {
            throw PairingFailure.keychain
        }
        return endpoint
    }

    func projectEndpoint(address: String, bearer: String, accountFingerprint: String? = nil,
                         sshHostFingerprint: String? = nil) -> CodexProjectEndpoint? {
        #if DEBUG
        if let fixture = CodexProjectEndpoint(fixtureAddress: address, bearer: bearer, environment: ProcessInfo.processInfo.environment,
                                              accountFingerprint: accountFingerprint) { return fixture }
        #endif
        return CodexProjectEndpoint(address: address, bearer: bearer, accountFingerprint: accountFingerprint,
                                    sshHostFingerprint: sshHostFingerprint)
    }

    func codexEndpoint(for profile: RemoteProfile, credential: String) -> CodexLocalEndpoint? {
        #if DEBUG
        if let fixture = CodexLocalEndpoint(projectFixture: profile, bearer: credential,
                                            environment: ProcessInfo.processInfo.environment) { return fixture }
        #endif
        return CodexLocalEndpoint(remote: profile, bearer: credential)
    }

    func openCodexProject(_ project: CodexProject, on connection: CodexProjectConnection,
                          accountFingerprint: String) throws -> UUID {
        guard let current = codexConnections.first(where: { $0.id == connection.id }),
              current.accountFingerprint == nil || current.accountFingerprint == accountFingerprint,
              let host = CodexRemoteHost(id: current.id, name: current.name, address: current.address,
                                         accountFingerprint: accountFingerprint, sshHostFingerprint: current.sshHostFingerprint) else {
            throw CodexLiveError.accountChanged
        }
        let index = profiles.firstIndex { $0.codexHostID == host.id && $0.codexProjectID == project.id }
        let profile = RemoteProfile(id: index.map { profiles[$0].id } ?? UUID(), host: host, project: project)
        var updated = profiles
        if let index { updated[index] = profile }
        else { updated.append(profile) }
        let hosts = codexHosts.contains(where: { $0.id == host.id }) ? codexHosts : codexHosts + [host]
        try savePairings(updated, hosts)
        return profile.id
    }

    func refreshSavedCodexProjects(_ projects: [CodexProject], on hostID: UUID) {
        guard let host = codexHosts.first(where: { $0.id == hostID }) else { return }
        let projectsByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        let updated = profiles.map { profile in
            guard profile.codexHostID == hostID, let projectID = profile.codexProjectID,
                  let project = projectsByID[projectID] else { return profile }
            return RemoteProfile(id: profile.id, host: host, project: project)
        }
        if profiles != updated { try? savePairings(updated, codexHosts) }
    }

    func removeCodexProjectShortcuts(_ project: CodexProject, on hostID: UUID) throws -> [UUID] {
        let removed = profiles.filter { $0.codexHostID == hostID && $0.codexProjectID == project.id }
        let ids = Set(removed.map(\.id))
        try savePairings(profiles.filter { !ids.contains($0.id) }, codexHosts)
        return removed.map(\.id)
    }

    func disconnectCodexHost(_ host: CodexProjectConnection) throws -> [UUID] {
        let removed = profiles.filter { $0.codexHostID == host.id || $0.id == host.id }
        let ids = Set(removed.map(\.id))
        let remaining = profiles.filter { !ids.contains($0.id) }
        let hosts = codexHosts.filter { $0.id != host.id }
        let metadata = try encodePairings(remaining, hosts)
        try KeychainToken.remove(host.id)
        defaults.set(metadata, forKey: metadataKey)
        profiles = remaining
        codexHosts = hosts
        return removed.map(\.id)
    }

    private func encodePairings(_ profiles: [RemoteProfile], _ hosts: [CodexRemoteHost]) throws -> Data {
        try JSONEncoder().encode(Pairings(profiles: profiles, codexHosts: hosts))
    }

    private func savePairings(_ profiles: [RemoteProfile], _ hosts: [CodexRemoteHost]) throws {
        defaults.set(try encodePairings(profiles, hosts), forKey: metadataKey)
        self.profiles = profiles
        codexHosts = hosts
    }

    func voice(for profile: RemoteProfile) -> NativeVoiceProfile? { voices[profile.id] }

    func hasVoiceRoute(for profile: RemoteProfile) -> Bool {
        profile.canUseSSHTalk || voice(for: profile) != nil
    }

    func pairVoice(_ voice: NativeVoiceProfile, token: String, talkToken: String? = nil, for profile: RemoteProfile) async throws {
        guard profile.kind == voice.kind, profiles.contains(where: { $0.id == profile.id }), RemoteProfile.validBearer(token),
              let chatHost = URL(string: profile.address)?.host?.lowercased(),
              URL(string: voice.address)?.host?.lowercased() == chatHost else {
            throw PairingFailure.invalid
        }
        let admittedToken: String
        switch voice.kind {
        case .hermes:
            switch voice.selectedHermesRoute {
            case .talkSubscription:
                guard let client = HermesTalkVoice(profile: voice, dashboardToken: token, talkToken: talkToken) else {
                    throw PairingFailure.invalid
                }
                try await client.checkAvailability()
            case .builtIn:
                guard let client = HermesLiveVoice(profile: voice, token: token) else { throw PairingFailure.invalid }
                try await client.checkAvailability()
            }
            admittedToken = token
        case .openClaw:
            let identity = try openClawIdentity(for: profile.id, create: true)
            guard let client = OpenClawTalk(profile: voice, token: token, identity: identity) else {
                throw PairingFailure.invalid
            }
            admittedToken = try await client.pair()
        case .retiredCodex, .devinCLI, .grokBuild, .acp:
            throw PairingFailure.invalid
        }
        try Task.checkCancellation()
        guard profiles.contains(where: { $0.id == profile.id }) else { throw PairingFailure.invalid }
        var updated = voices
        updated[profile.id] = voice
        let metadata = try JSONEncoder().encode(updated)
        try KeychainToken.save(admittedToken, for: profile.id, purpose: "voice")
        if voice.kind == .hermes, voice.selectedHermesRoute == .talkSubscription, let talkToken {
            try KeychainToken.save(talkToken, for: profile.id, purpose: "hermes-talk")
        } else {
            try KeychainToken.remove(profile.id, purpose: "hermes-talk")
        }
        defaults.set(metadata, forKey: voiceKey)
        voices = updated
    }

    func subscriptionVoices(for profile: RemoteProfile) async throws -> [String] {
        try await voiceCatalog(for: profile, harness: .codex).voices
    }

    func voiceCatalog(for profile: RemoteProfile, harness: VoiceHarness) async throws -> VoiceRouteCatalog {
        guard profile.canUseSSHTalk, harness == .antigravity || voice(for: profile) == nil else {
            return VoiceRouteCatalog(voices: [], supportsPreview: false)
        }
        guard let credential = bearer(for: profile) else { throw PairingFailure.keychain }
        return try await profile.voiceCatalog(for: harness, credential: credential)
    }

    func voicePreviewClient(for profile: RemoteProfile, harness: VoiceHarness) -> (any HermesTalkCalling)? {
        guard profile.canUseSSHTalk, harness == .antigravity || voice(for: profile) == nil,
              let credential = bearer(for: profile) else { return nil }
        return profile.makeSSHTalk(for: harness, credential: credential)
    }

    func voiceLink(for profile: RemoteProfile) throws -> NativeVoiceLink {
        if profile.canUseSSHTalk, voice(for: profile) == nil {
            guard let credential = bearer(for: profile),
                  let talk = profile.makeHermesSSHTalk(credential: credential) else { throw PairingFailure.keychain }
            return .hermesTalk(talk, allowsVoiceSelection: true)
        }
        guard let voice = voices[profile.id], voice.kind == profile.kind,
              let token = KeychainToken.read(profile.id, purpose: "voice") else { throw PairingFailure.keychain }
        if voice.kind == .hermes, voice.selectedHermesRoute == .talkSubscription {
            let talkToken = KeychainToken.read(profile.id, purpose: "hermes-talk")
            guard let client = HermesTalkVoice(profile: voice, dashboardToken: token, talkToken: talkToken) else {
                throw PairingFailure.invalid
            }
            return .hermesTalk(client, allowsVoiceSelection: false)
        }
        if let hermes = HermesLiveVoice(profile: voice, token: token) { return .hermes(hermes) }
        let identity = try openClawIdentity(for: profile.id, create: false)
        if let claw = OpenClawTalk(profile: voice, token: token, identity: identity) { return .openClaw(claw) }
        throw PairingFailure.invalid
    }

    private func openClawIdentity(for id: UUID, create: Bool) throws -> OpenClawDeviceIdentity {
        if let stored = KeychainToken.read(id, purpose: "openclaw-device"),
           let bytes = Data(base64Encoded: stored) {
            return try OpenClawDeviceIdentity(rawRepresentation: bytes)
        }
        guard create else { throw PairingFailure.keychain }
        let identity = OpenClawDeviceIdentity()
        try KeychainToken.save(identity.rawRepresentation.base64EncodedString(), for: id, purpose: "openclaw-device")
        return identity
    }

    func forget(_ profile: RemoteProfile) throws {
        let remaining = profiles.filter { $0.id != profile.id }
        let metadata = try encodePairings(remaining, codexHosts)
        let notificationCredential = profile.kind == .hermes && profile.isMuxPaired ? bearer(for: profile) : nil
        if profile.codexHostID == nil, !codexHosts.contains(where: { $0.id == profile.id }) {
            try KeychainToken.remove(profile.id)
        }
        try KeychainToken.remove(profile.id, purpose: "voice")
        try KeychainToken.remove(profile.id, purpose: "hermes-talk")
        try KeychainToken.remove(profile.id, purpose: "openclaw-device")
        voices.removeValue(forKey: profile.id)
        defaults.set(try JSONEncoder().encode(voices), forKey: voiceKey)
        defaults.set(metadata, forKey: metadataKey)
        profiles = remaining
        NotificationReplyStore.shared?.removeWorkspace(profile.id)
        if let notificationCredential,
           let environment = Bundle.main.object(forInfoDictionaryKey: "RiptidePushEnvironment") as? String,
           ["development", "production"].contains(environment) {
            Task {
                try? await profile.registerHermesNotifications(credential: notificationCredential, token: nil,
                                                                environment: environment, policy: .init())
            }
        }
    }
}

enum CodexProjectConnection: Identifiable {
    case paired(CodexRemoteHost)
    case legacy(RemoteProfile)

    var id: UUID { switch self {
        case .paired(let host): host.id
        case .legacy(let profile): profile.id
    } }
    var name: String { switch self {
        case .paired(let host): host.name
        case .legacy(let profile): profile.name
    } }
    var address: String { switch self {
        case .paired(let host): host.address
        case .legacy(let profile): profile.address
    } }
    var accountFingerprint: String? { switch self {
        case .paired(let host): host.accountFingerprint
        case .legacy(let profile): profile.accountFingerprint
    } }
    var sshHostFingerprint: String? { switch self {
        case .paired(let host): host.sshHostFingerprint
        case .legacy(let profile): profile.sshHostFingerprint
    } }
}

enum NativeVoiceLink {
    case hermes(HermesLiveVoice)
    case hermesTalk(any HermesTalkCalling, allowsVoiceSelection: Bool)
    case openClaw(OpenClawTalk)
}

enum PairingFailure: LocalizedError {
    case invalid, mainNotFound, keychain

    var errorDescription: String? {
        switch self {
        case .invalid: "Check the endpoint, workspace path, and pairing details."
        case .mainNotFound: "The agent did not list that main chat in the paired workspace."
        case .keychain: "Riptide couldn’t access this remote’s credential in Keychain."
        }
    }
}

enum KeychainToken {
    private struct CacheKey: Hashable {
        let id: UUID
        let purpose: String?
    }

    private enum CachedValue {
        case present(String)
        case missing
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [CacheKey: CachedValue] = [:]

    private static func query(_ id: UUID, purpose: String?) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.riptide.client.remote" + (purpose.map { ".\($0)" } ?? ""),
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false]
    }

    static func save(_ token: String, for id: UUID, purpose: String? = nil) throws {
        let key = query(id, purpose: purpose)
        var attributes = key
        let bytes = Data(token.utf8)
        attributes[kSecValueData as String] = bytes
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(key as CFDictionary, [kSecValueData as String: bytes] as CFDictionary) == errSecSuccess else {
                throw PairingFailure.keychain
            }
        } else if status != errSecSuccess {
            throw PairingFailure.keychain
        }
        cacheLock.lock()
        cache[CacheKey(id: id, purpose: purpose)] = .present(token)
        cacheLock.unlock()
    }

    static func read(_ id: UUID, purpose: String? = nil) -> String? {
        let cacheKey = CacheKey(id: id, purpose: purpose)
        cacheLock.lock()
        if let cached = cache[cacheKey] {
            cacheLock.unlock()
            switch cached {
            case .present(let token): return token
            case .missing: return nil
            }
        }
        cacheLock.unlock()

        var attributes = query(id, purpose: purpose)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        let value: String?
        if status == errSecSuccess, let data = result as? Data {
            value = String(data: data, encoding: .utf8)
        } else {
            value = nil
        }

        // Only cache definitive hits or definitive item-not-found so transient lock-state errors can retry.
        if status == errSecSuccess || status == errSecItemNotFound {
            cacheLock.lock()
            cache[cacheKey] = value.map(CachedValue.present) ?? .missing
            cacheLock.unlock()
        }
        return value
    }

    static func remove(_ id: UUID, purpose: String? = nil) throws {
        let status = SecItemDelete(query(id, purpose: purpose) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PairingFailure.keychain }
        cacheLock.lock()
        cache[CacheKey(id: id, purpose: purpose)] = .missing
        cacheLock.unlock()
    }
}

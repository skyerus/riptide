import Foundation
import Observation
import RiptideCore
import Security

@MainActor
@Observable
final class RemoteStore {
    private(set) var profiles: [RemoteProfile]
    private(set) var codexHosts: [CodexRemoteHost]
    private(set) var orphanedDeviceKeys: [OrphanedDeviceKey]
    private(set) var restoredPinnedIDs: [UUID]
    private(set) var restoredFromVault: Bool
    private var voices: [UUID: NativeVoiceProfile]
    private var pinnedIDs: Set<UUID>
    private let defaults: UserDefaults
    private let vault: any RemoteConnectionVaultStore
    private let metadataKey = "riptide.remote-pairings.v2"
    private let legacyMetadataKey = "riptide.remote-profiles.v1"
    private struct Pairings: Codable {
        let profiles: [RemoteProfile]
        let codexHosts: [CodexRemoteHost]
    }
    private let voiceKey = "riptide.native-voice-profiles.v1"

    var vaultSyncMode: RemoteConnectionVaultSyncMode { vault.syncMode }
    var recoverableKeyCount: Int { orphanedDeviceKeys.count }

    var suggestedRecoveryEndpoint: String {
        profiles.compactMap { $0.resolvedWSMuxURL()?.absoluteString }.first ?? ""
    }

    init(defaults: UserDefaults, vault: (any RemoteConnectionVaultStore)? = nil) {
        self.defaults = defaults
        let resolvedVault = vault ?? KeychainRemoteVault()
        self.vault = resolvedVault

        let stored = defaults.data(forKey: metadataKey)
            .flatMap { try? JSONDecoder().decode(Pairings.self, from: $0) }
        let loadedProfiles = stored?.profiles ?? defaults.data(forKey: legacyMetadataKey)
            .flatMap { try? JSONDecoder().decode([RemoteProfile].self, from: $0) } ?? []
        let loadedVoices = defaults.data(forKey: voiceKey)
            .flatMap { try? JSONDecoder().decode([UUID: NativeVoiceProfile].self, from: $0) } ?? [:]
        let loadedFavorites = defaults.stringArray(forKey: "workspace.favorites") ?? []
        let wsStore = UserDefaultsSSHHostWSMuxStore(defaults: defaults)

        let reconciled = RemoteConnectionReconciler.reconcile(
            defaultsProfiles: loadedProfiles,
            defaultsVoices: loadedVoices,
            defaultsFavorites: loadedFavorites,
            vault: resolvedVault,
            wsMuxStore: wsStore
        )

        profiles = reconciled.profiles
        codexHosts = []
        voices = reconciled.voices
        restoredPinnedIDs = reconciled.restoredPinnedIDs
        restoredFromVault = reconciled.restoredFromVault
        orphanedDeviceKeys = reconciled.orphanedDeviceKeys
        let effectivePinned = loadedFavorites.isEmpty
            ? Set(reconciled.restoredPinnedIDs)
            : Set(loadedFavorites.compactMap(UUID.init(uuidString:)))
        pinnedIDs = effectivePinned

        // Backfill or upgrade durable Keychain records & credentials for all active profiles.
        for record in reconciled.recordsToPersist {
            try? resolvedVault.saveRecord(record)
        }
        for profile in profiles {
            if let existingCredential = resolvedVault.readCredential(id: profile.id, purpose: nil) {
                try? resolvedVault.saveCredential(existingCredential, id: profile.id, purpose: nil)
            }
            if voices[profile.id] != nil,
               let voiceCred = resolvedVault.readCredential(id: profile.id, purpose: "voice") {
                try? resolvedVault.saveCredential(voiceCred, id: profile.id, purpose: "voice")
            }
            if let talkCred = resolvedVault.readCredential(id: profile.id, purpose: "hermes-talk") {
                try? resolvedVault.saveCredential(talkCred, id: profile.id, purpose: "hermes-talk")
            }
        }

        let needsDefaultsSync = reconciled.restoredFromVault
            || profiles != loadedProfiles
            || !(stored?.codexHosts ?? []).isEmpty
            || voices != loadedVoices
        if needsDefaultsSync {
            try? savePairings(profiles, [], persistToVault: false)
            if let encodedVoices = try? JSONEncoder().encode(voices) {
                defaults.set(encodedVoices, forKey: voiceKey)
            }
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
        let updatedProfiles = profiles + [pairedProfile]
        let metadata = try encodePairings(updatedProfiles, codexHosts)
        try vault.saveCredential(credential, id: pairedProfile.id, purpose: nil)
        let record = PersistedRemoteRecord(
            profile: pairedProfile,
            voice: voices[pairedProfile.id],
            order: updatedProfiles.count - 1,
            pinned: pinnedIDs.contains(pairedProfile.id)
        )
        try? vault.saveRecord(record)
        defaults.set(metadata, forKey: metadataKey)
        profiles = updatedProfiles
        refreshOrphanedKeys()
    }

    func updateDisplayName(_ name: String, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateDisplayName(name)
        guard updated[index].name != profiles[index].name, let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
        persistVaultRecord(at: index)
    }

    func updateActivityTitle(_ title: String, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateActivityTitle(title)
        guard updated[index].activityTitle != profiles[index].activityTitle,
              let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
        persistVaultRecord(at: index)
    }

    func updateSenderName(_ sender: String?, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateSenderName(sender)
        guard updated[index].senderName != profiles[index].senderName,
              let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
        persistVaultRecord(at: index)
    }

    func updateWSMuxURL(_ url: String?, for id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        updated[index].updateWSMuxURL(url)
        guard updated[index].wsMuxURL != profiles[index].wsMuxURL,
              let metadata = try? encodePairings(updated, codexHosts) else { return }
        defaults.set(metadata, forKey: metadataKey)
        profiles = updated
        persistVaultRecord(at: index)
    }

    func syncPinnedIDs(_ ids: Set<UUID>) {
        guard pinnedIDs != ids else { return }
        let changed = pinnedIDs.symmetricDifference(ids)
        pinnedIDs = ids
        for (index, profile) in profiles.enumerated() where changed.contains(profile.id) {
            persistVaultRecord(at: index)
        }
    }

    func discoverRecoverableConnections(endpoint: String) async throws -> [DiscoveredRemoteConnection] {
        #if DEBUG
        if ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_RECOVERY_KEYS"] == "1" {
            return try await fixtureDiscoverRecoverableConnections(endpoint: endpoint)
        }
        #endif
        return try await RemoteConnectionRecovery.discover(
            endpoint: endpoint,
            keys: orphanedDeviceKeys,
            existingProfiles: profiles
        )
    }

    @discardableResult
    func restoreDiscoveredConnections(_ discovered: [DiscoveredRemoteConnection]) throws -> Int {
        var updatedProfiles = profiles
        var added = 0
        for item in discovered {
            guard !updatedProfiles.contains(where: { $0.id == item.profile.id }) else { continue }
            try vault.saveCredential(item.credential, id: item.profile.id, purpose: nil)
            let order = updatedProfiles.count
            let record = PersistedRemoteRecord(
                profile: item.profile,
                voice: voices[item.profile.id],
                order: order,
                pinned: pinnedIDs.contains(item.profile.id)
            )
            try? vault.saveRecord(record)
            updatedProfiles.append(item.profile)
            added += 1
        }
        guard added > 0 else { return 0 }
        let metadata = try encodePairings(updatedProfiles, codexHosts)
        defaults.set(metadata, forKey: metadataKey)
        profiles = updatedProfiles
        refreshOrphanedKeys()
        return added
    }

    func bearer(for profile: RemoteProfile) -> String? {
        guard profile.kind != .retiredCodex else { return nil }
        return vault.readCredential(id: profile.id, purpose: nil)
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
              let bearer = vault.readCredential(id: current.id, purpose: nil),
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
        try vault.removeCredential(id: host.id, purpose: nil)
        for id in ids { try? vault.removeRecord(id: id) }
        defaults.set(metadata, forKey: metadataKey)
        profiles = remaining
        codexHosts = hosts
        return removed.map(\.id)
    }

    private func encodePairings(_ profiles: [RemoteProfile], _ hosts: [CodexRemoteHost]) throws -> Data {
        try JSONEncoder().encode(Pairings(profiles: profiles, codexHosts: hosts))
    }

    private func savePairings(_ profiles: [RemoteProfile], _ hosts: [CodexRemoteHost],
                              persistToVault: Bool = true) throws {
        defaults.set(try encodePairings(profiles, hosts), forKey: metadataKey)
        self.profiles = profiles
        codexHosts = hosts
        if persistToVault {
            for index in profiles.indices {
                persistVaultRecord(at: index)
            }
        }
    }

    private func persistVaultRecord(at index: Int) {
        guard profiles.indices.contains(index) else { return }
        let profile = profiles[index]
        guard profile.kind != .retiredCodex else { return }
        let record = PersistedRemoteRecord(
            profile: profile,
            voice: voices[profile.id],
            order: index,
            pinned: pinnedIDs.contains(profile.id)
        )
        try? vault.saveRecord(record)
    }

    private func refreshOrphanedKeys() {
        orphanedDeviceKeys = RemoteConnectionReconciler.orphanedKeys(
            excluding: Set(profiles.map(\.id)),
            in: vault
        )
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
        guard let profileIndex = profiles.firstIndex(where: { $0.id == profile.id }) else { throw PairingFailure.invalid }
        var updated = voices
        updated[profile.id] = voice
        let metadata = try JSONEncoder().encode(updated)
        try vault.saveCredential(admittedToken, id: profile.id, purpose: "voice")
        if voice.kind == .hermes, voice.selectedHermesRoute == .talkSubscription, let talkToken {
            try vault.saveCredential(talkToken, id: profile.id, purpose: "hermes-talk")
        } else {
            try vault.removeCredential(id: profile.id, purpose: "hermes-talk")
        }
        defaults.set(metadata, forKey: voiceKey)
        voices = updated
        persistVaultRecord(at: profileIndex)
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
              let token = vault.readCredential(id: profile.id, purpose: "voice") else { throw PairingFailure.keychain }
        if voice.kind == .hermes, voice.selectedHermesRoute == .talkSubscription {
            let talkToken = vault.readCredential(id: profile.id, purpose: "hermes-talk")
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
        if let stored = vault.readCredential(id: id, purpose: "openclaw-device"),
           let bytes = Data(base64Encoded: stored) {
            return try OpenClawDeviceIdentity(rawRepresentation: bytes)
        }
        guard create else { throw PairingFailure.keychain }
        let identity = OpenClawDeviceIdentity()
        try vault.saveCredential(identity.rawRepresentation.base64EncodedString(), id: id, purpose: "openclaw-device")
        return identity
    }

    func forget(_ profile: RemoteProfile) throws {
        let remaining = profiles.filter { $0.id != profile.id }
        let metadata = try encodePairings(remaining, codexHosts)
        let notificationCredential = profile.kind == .hermes && profile.isMuxPaired ? bearer(for: profile) : nil
        if profile.codexHostID == nil, !codexHosts.contains(where: { $0.id == profile.id }) {
            try vault.removeCredential(id: profile.id, purpose: nil)
        }
        try vault.removeRecord(id: profile.id)
        try vault.removeCredential(id: profile.id, purpose: "voice")
        try vault.removeCredential(id: profile.id, purpose: "hermes-talk")
        try vault.removeCredential(id: profile.id, purpose: "openclaw-device")
        voices.removeValue(forKey: profile.id)
        pinnedIDs.remove(profile.id)
        defaults.set(try JSONEncoder().encode(voices), forKey: voiceKey)
        defaults.set(metadata, forKey: metadataKey)
        profiles = remaining
        for index in profiles.indices {
            persistVaultRecord(at: index)
        }
        refreshOrphanedKeys()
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

    #if DEBUG
    private func fixtureDiscoverRecoverableConnections(endpoint: String) async throws -> [DiscoveredRemoteConnection] {
        guard let url = RemoteConnectionRecovery.normalizedEndpoint(endpoint) else {
            throw RemoteConnectionRecoveryError.invalidEndpoint
        }
        guard !orphanedDeviceKeys.isEmpty else {
            throw RemoteConnectionRecoveryError.noKeys
        }
        let samples: [(name: String, workspace: String, mainID: String, sender: String)] = [
            ("Main Hermes", "/srv/hermes", "demo-main-hermes", "Skye"),
            ("Studio Ops", "/srv/hermes/profiles/studio-ops/workspace", "demo-studio-ops", "Skye"),
            ("Accounts Desk", "/srv/hermes/profiles/accounts/workspace", "demo-accounts", "Skye"),
        ]
        var result: [DiscoveredRemoteConnection] = []
        for (index, key) in orphanedDeviceKeys.enumerated() where index < samples.count {
            let sample = samples[index]
            if let profile = RemoteProfile(
                id: key.id,
                kind: .hermes,
                name: sample.name,
                address: url.absoluteString,
                workspace: sample.workspace,
                mainSessionID: sample.mainID,
                wsMuxURL: url.absoluteString,
                senderName: sample.sender
            ) {
                let alreadyConnected = profiles.contains {
                    $0.workspace == profile.workspace && $0.mainSessionID == profile.mainSessionID
                }
                result.append(DiscoveredRemoteConnection(
                    id: key.id,
                    profile: profile,
                    credential: key.credential,
                    alreadyConnected: alreadyConnected
                ))
            }
        }
        return result
    }
    #endif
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

final class KeychainRemoteVault: RemoteConnectionVaultStore, @unchecked Sendable {
    private let servicePrefix: String
    private let stateLock = NSLock()
    private var syncedWritesAvailable = true

    init(servicePrefix: String = "app.riptide.client.remote") {
        self.servicePrefix = servicePrefix
    }

    private var profileService: String { "\(servicePrefix).profile" }

    private func credentialService(for purpose: String?) -> String {
        purpose.map { "\(servicePrefix).\($0)" } ?? servicePrefix
    }

    var syncMode: RemoteConnectionVaultSyncMode {
        stateLock.withLock { syncedWritesAvailable ? .iCloudKeychain : .deviceKeychain }
    }

    func loadRecords() -> [PersistedRemoteRecord] {
        let items = KeychainToken.allItems(service: profileService)
        let decoder = JSONDecoder()
        return items.compactMap { item in
            try? decoder.decode(PersistedRemoteRecord.self, from: item.data)
        }
    }

    func saveRecord(_ record: PersistedRemoteRecord) throws {
        let data = try JSONEncoder().encode(record)
        let savedSynchronizable = try KeychainToken.saveData(
            data,
            service: profileService,
            account: record.profile.id.uuidString,
            preferSynchronizable: true
        )
        if !savedSynchronizable {
            stateLock.withLock { syncedWritesAvailable = false }
        }
    }

    func removeRecord(id: UUID) throws {
        try KeychainToken.removeData(service: profileService, account: id.uuidString)
    }

    func readCredential(id: UUID, purpose: String?) -> String? {
        if servicePrefix == "app.riptide.client.remote" {
            return KeychainToken.read(id, purpose: purpose)
        }
        let (data, _) = KeychainToken.readData(service: credentialService(for: purpose), account: id.uuidString)
        return data.flatMap { String(data: $0, encoding: .utf8) }
    }

    func saveCredential(_ value: String, id: UUID, purpose: String?) throws {
        let savedSynchronizable: Bool
        if servicePrefix == "app.riptide.client.remote" {
            savedSynchronizable = try KeychainToken.save(value, for: id, purpose: purpose, preferSynchronizable: true)
        } else {
            savedSynchronizable = try KeychainToken.saveData(
                Data(value.utf8),
                service: credentialService(for: purpose),
                account: id.uuidString,
                preferSynchronizable: true
            )
        }
        if !savedSynchronizable {
            stateLock.withLock { syncedWritesAvailable = false }
        }
    }

    func removeCredential(id: UUID, purpose: String?) throws {
        if servicePrefix == "app.riptide.client.remote" {
            try KeychainToken.remove(id, purpose: purpose)
        } else {
            try KeychainToken.removeData(service: credentialService(for: purpose), account: id.uuidString)
        }
    }

    func allPrimaryCredentials() -> [(id: UUID, credential: String)] {
        KeychainToken.allItems(service: credentialService(for: nil)).compactMap { item in
            guard let id = UUID(uuidString: item.account),
                  let credential = String(data: item.data, encoding: .utf8) else { return nil }
            return (id, credential)
        }
    }
}

#if DEBUG
final class EphemeralRemoteVault: RemoteConnectionVaultStore, @unchecked Sendable {
    let syncMode: RemoteConnectionVaultSyncMode
    private let lock = NSLock()
    private var records: [UUID: PersistedRemoteRecord] = [:]
    private var credentials: [String: String] = [:]

    init(
        syncMode: RemoteConnectionVaultSyncMode = .ephemeral,
        seededRecords: [PersistedRemoteRecord] = [],
        seededCredentials: [(UUID, String?, String)] = []
    ) {
        self.syncMode = syncMode
        for record in seededRecords {
            records[record.profile.id] = record
        }
        for (id, purpose, value) in seededCredentials {
            credentials["\(id.uuidString)::\(purpose ?? "")"] = value
        }
    }

    private func credKey(_ id: UUID, _ purpose: String?) -> String {
        "\(id.uuidString)::\(purpose ?? "")"
    }

    func loadRecords() -> [PersistedRemoteRecord] {
        lock.withLock { Array(records.values) }
    }

    func saveRecord(_ record: PersistedRemoteRecord) throws {
        lock.withLock { records[record.profile.id] = record }
    }

    func removeRecord(id: UUID) throws {
        _ = lock.withLock { records.removeValue(forKey: id) }
    }

    func readCredential(id: UUID, purpose: String?) -> String? {
        lock.withLock { credentials[credKey(id, purpose)] }
    }

    func saveCredential(_ value: String, id: UUID, purpose: String?) throws {
        lock.withLock { credentials[credKey(id, purpose)] = value }
    }

    func removeCredential(id: UUID, purpose: String?) throws {
        _ = lock.withLock { credentials.removeValue(forKey: credKey(id, purpose)) }
    }

    func allPrimaryCredentials() -> [(id: UUID, credential: String)] {
        lock.withLock {
            credentials.compactMap { key, value in
                guard key.hasSuffix("::"),
                      let id = UUID(uuidString: String(key.dropLast(2))) else { return nil }
                return (id, value)
            }
        }
    }
}
#endif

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

    static func serviceName(for purpose: String?) -> String {
        "app.riptide.client.remote" + (purpose.map { ".\($0)" } ?? "")
    }

    private static func baseQuery(service: String, account: String, synchronizable: Any) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable,
        ]
    }

    @discardableResult
    static func saveData(_ bytes: Data, service: String, account: String, preferSynchronizable: Bool = true) throws -> Bool {
        if preferSynchronizable {
            let syncStatus = upsertData(
                bytes,
                service: service,
                account: account,
                synchronizable: true,
                accessible: kSecAttrAccessibleAfterFirstUnlock
            )
            if syncStatus == errSecSuccess {
                // Remove any legacy non-synchronizable duplicate so one canonical Keychain item exists.
                _ = SecItemDelete(baseQuery(service: service, account: account, synchronizable: false) as CFDictionary)
                return true
            }
            if syncStatus != errSecMissingEntitlement && syncStatus != errSecUnimplemented && syncStatus != errSecParam {
                throw PairingFailure.keychain
            }
        }
        let localStatus = upsertData(
            bytes,
            service: service,
            account: account,
            synchronizable: false,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        guard localStatus == errSecSuccess else { throw PairingFailure.keychain }
        return false
    }

    private static func upsertData(
        _ bytes: Data,
        service: String,
        account: String,
        synchronizable: Bool,
        accessible: CFString
    ) -> OSStatus {
        let key = baseQuery(service: service, account: account, synchronizable: synchronizable)
        var attributes = key
        attributes[kSecValueData as String] = bytes
        attributes[kSecAttrAccessible as String] = accessible
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            return SecItemUpdate(
                key as CFDictionary,
                [
                    kSecValueData as String: bytes,
                    kSecAttrAccessible as String: accessible,
                ] as CFDictionary
            )
        }
        return status
    }

    static func readData(service: String, account: String) -> (data: Data?, status: OSStatus) {
        // Check synchronizable (iCloud Keychain) first, then legacy local Keychain.
        for sync in [true, false] {
            var attributes = baseQuery(service: service, account: account, synchronizable: sync)
            attributes[kSecReturnData as String] = true
            attributes[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(attributes as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                return (data, status)
            }
            if status != errSecItemNotFound && status != errSecMissingEntitlement && status != errSecUnimplemented {
                return (nil, status)
            }
        }
        return (nil, errSecItemNotFound)
    }

    static func removeData(service: String, account: String) throws {
        for sync in [true, false] {
            let status = SecItemDelete(baseQuery(service: service, account: account, synchronizable: sync) as CFDictionary)
            guard status == errSecSuccess
                    || status == errSecItemNotFound
                    || status == errSecMissingEntitlement
                    || status == errSecUnimplemented else {
                throw PairingFailure.keychain
            }
        }
    }

    static func allItems(service: String) -> [(account: String, data: Data)] {
        var byAccount: [String: (data: Data, synchronizable: Bool)] = [:]
        for sync in [false, true] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrSynchronizable as String: sync,
                kSecReturnAttributes as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let rows = result as? [[String: Any]] else { continue }
            for row in rows {
                guard let account = row[kSecAttrAccount as String] as? String,
                      let data = row[kSecValueData as String] as? Data else { continue }
                if sync || byAccount[account] == nil {
                    byAccount[account] = (data, sync)
                }
            }
        }
        return byAccount
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value.data) }
    }

    @discardableResult
    static func save(_ token: String, for id: UUID, purpose: String? = nil, preferSynchronizable: Bool = true) throws -> Bool {
        let synced = try saveData(
            Data(token.utf8),
            service: serviceName(for: purpose),
            account: id.uuidString,
            preferSynchronizable: preferSynchronizable
        )
        cacheLock.lock()
        cache[CacheKey(id: id, purpose: purpose)] = .present(token)
        cacheLock.unlock()
        return synced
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

        let (data, status) = readData(service: serviceName(for: purpose), account: id.uuidString)
        let value = data.flatMap { String(data: $0, encoding: .utf8) }

        // Only cache definitive hits or definitive item-not-found so transient lock-state errors can retry.
        if status == errSecSuccess || status == errSecItemNotFound {
            cacheLock.lock()
            cache[cacheKey] = value.map(CachedValue.present) ?? .missing
            cacheLock.unlock()
        }
        return value
    }

    static func remove(_ id: UUID, purpose: String? = nil) throws {
        try removeData(service: serviceName(for: purpose), account: id.uuidString)
        cacheLock.lock()
        cache[CacheKey(id: id, purpose: purpose)] = .missing
        cacheLock.unlock()
    }
}

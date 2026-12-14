import Foundation

/// A durable, per-connection record stored in Keychain so paired agent connections survive
/// app deletion/reinstall and sync across devices when iCloud Keychain is enabled.
public struct PersistedRemoteRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let profile: RemoteProfile
    public let voice: NativeVoiceProfile?
    public let order: Int?
    public let pinned: Bool
    public let updatedAt: Date

    public init(
        version: Int = Self.currentVersion,
        profile: RemoteProfile,
        voice: NativeVoiceProfile? = nil,
        order: Int? = nil,
        pinned: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.profile = profile
        self.voice = voice
        self.order = order
        self.pinned = pinned
        self.updatedAt = updatedAt
    }

    /// Compares the persisted payload while ignoring `updatedAt` so idempotent saves avoid churn.
    public func hasSameContent(as other: PersistedRemoteRecord) -> Bool {
        version == other.version
            && profile == other.profile
            && voice == other.voice
            && order == other.order
            && pinned == other.pinned
    }
}

public enum RemoteConnectionVaultSyncMode: String, Equatable, Sendable {
    case iCloudKeychain
    case deviceKeychain
    case ephemeral

    public var title: String {
        switch self {
        case .iCloudKeychain: "iCloud Keychain"
        case .deviceKeychain: "Device Keychain"
        case .ephemeral: "Not backed up"
        }
    }

    public var summary: String {
        switch self {
        case .iCloudKeychain:
            "Connections and device keys stay in Keychain across reinstalls and sync when iCloud Keychain is enabled."
        case .deviceKeychain:
            "Connections and device keys stay in this device’s Keychain across reinstalls."
        case .ephemeral:
            "Fixture session storage is isolated from Keychain."
        }
    }
}

/// An Ed25519 device key still present in Keychain without a corresponding paired `RemoteProfile`.
public struct OrphanedDeviceKey: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let credential: String
    public let publicKey: String

    public init(id: UUID, credential: String, publicKey: String) {
        self.id = id
        self.credential = credential
        self.publicKey = publicKey
    }
}

public protocol RemoteConnectionVaultStore: Sendable {
    var syncMode: RemoteConnectionVaultSyncMode { get }
    func loadRecords() -> [PersistedRemoteRecord]
    func saveRecord(_ record: PersistedRemoteRecord) throws
    func removeRecord(id: UUID) throws
    func readCredential(id: UUID, purpose: String?) -> String?
    func saveCredential(_ value: String, id: UUID, purpose: String?) throws
    func removeCredential(id: UUID, purpose: String?) throws
    func allPrimaryCredentials() -> [(id: UUID, credential: String)]
}

public struct ReconciledRemoteState: Equatable, Sendable {
    public let profiles: [RemoteProfile]
    public let voices: [UUID: NativeVoiceProfile]
    public let restoredPinnedIDs: [UUID]
    public let restoredFromVault: Bool
    public let recordsToPersist: [PersistedRemoteRecord]
    public let orphanedDeviceKeys: [OrphanedDeviceKey]
}

public enum RemoteConnectionReconciler {
    /// Reconciles `UserDefaults` pairings with durable Keychain vault records.
    ///
    /// - Restores valid profiles, voice routes, order, and pinned state from Keychain after an app
    ///   reinstall or iCloud Keychain sync.
    /// - Backfills existing `UserDefaults` pairings into Keychain when upgrading from older builds.
    /// - Discovers orphaned Ed25519 device keys left behind in Keychain without profile metadata.
    public static func reconcile(
        defaultsProfiles: [RemoteProfile],
        defaultsVoices: [UUID: NativeVoiceProfile],
        defaultsFavorites: [String],
        vault: any RemoteConnectionVaultStore,
        wsMuxStore: any SSHHostWSMuxStore,
        now: Date = Date()
    ) -> ReconciledRemoteState {
        let filteredDefaults = defaultsProfiles
            .filter { $0.kind != .retiredCodex }
            .map { profile -> RemoteProfile in
                var migrated = profile
                if migrated.wsMuxURL == nil, let resolved = migrated.resolvedWSMuxURL(wsMuxStore: wsMuxStore) {
                    migrated.updateWSMuxURL(resolved.absoluteString)
                }
                return migrated
            }

        let vaultRecordsByID: [UUID: PersistedRemoteRecord] = Dictionary(
            vault.loadRecords()
                .filter { $0.profile.kind != .retiredCodex }
                .map { ($0.profile.id, $0) },
            uniquingKeysWith: { first, second in
                first.updatedAt >= second.updatedAt ? first : second
            }
        )

        var mergedProfiles: [RemoteProfile] = []
        var seenIDs = Set<UUID>()
        var mergedVoices: [UUID: NativeVoiceProfile] = [:]
        var restoredFromVault = false

        // 1. Preserve currently stored UserDefaults profiles (order intact), merging any newer vault voice.
        for profile in filteredDefaults where seenIDs.insert(profile.id).inserted {
            mergedProfiles.append(profile)
            if let voice = defaultsVoices[profile.id] {
                mergedVoices[profile.id] = voice
            } else if let vaultVoice = vaultRecordsByID[profile.id]?.voice,
                      vault.readCredential(id: profile.id, purpose: "voice") != nil {
                mergedVoices[profile.id] = vaultVoice
            }
        }

        // 2. Restore any durable vault profiles missing from UserDefaults (reinstall or iCloud Keychain sync).
        let vaultOnly = vaultRecordsByID.values
            .filter { !seenIDs.contains($0.profile.id) }
            .filter { vault.readCredential(id: $0.profile.id, purpose: nil) != nil }
            .sorted { lhs, rhs in
                let leftOrder = lhs.order ?? Int.max
                let rightOrder = rhs.order ?? Int.max
                if leftOrder != rightOrder { return leftOrder < rightOrder }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                return lhs.profile.id.uuidString < rhs.profile.id.uuidString
            }

        for record in vaultOnly where seenIDs.insert(record.profile.id).inserted {
            var restored = record.profile
            if restored.wsMuxURL == nil, let resolved = restored.resolvedWSMuxURL(wsMuxStore: wsMuxStore) {
                restored.updateWSMuxURL(resolved.absoluteString)
            }
            mergedProfiles.append(restored)
            restoredFromVault = true
            if let vaultVoice = record.voice,
               vault.readCredential(id: restored.id, purpose: "voice") != nil {
                mergedVoices[restored.id] = vaultVoice
            }
        }

        let favoriteSet = Set(defaultsFavorites)
        var restoredPinnedIDs: [UUID] = []
        if defaultsFavorites.isEmpty {
            restoredPinnedIDs = mergedProfiles.compactMap { profile in
                vaultRecordsByID[profile.id]?.pinned == true ? profile.id : nil
            }
        }
        let effectivePinnedSet = defaultsFavorites.isEmpty
            ? Set(restoredPinnedIDs.map(\.uuidString))
            : favoriteSet

        // 3. Determine which records need backfilling or updating in Keychain.
        var recordsToPersist: [PersistedRemoteRecord] = []
        for (index, profile) in mergedProfiles.enumerated() {
            guard vault.readCredential(id: profile.id, purpose: nil) != nil else { continue }
            let desired = PersistedRemoteRecord(
                profile: profile,
                voice: mergedVoices[profile.id],
                order: index,
                pinned: effectivePinnedSet.contains(profile.id.uuidString),
                updatedAt: now
            )
            if let existing = vaultRecordsByID[profile.id], existing.hasSameContent(as: desired) {
                continue
            }
            recordsToPersist.append(desired)
        }

        let orphaned = orphanedKeys(excluding: seenIDs, in: vault)

        return ReconciledRemoteState(
            profiles: mergedProfiles,
            voices: mergedVoices,
            restoredPinnedIDs: restoredPinnedIDs,
            restoredFromVault: restoredFromVault,
            recordsToPersist: recordsToPersist,
            orphanedDeviceKeys: orphaned
        )
    }

    public static func orphanedKeys(
        excluding pairedIDs: Set<UUID>,
        in vault: any RemoteConnectionVaultStore
    ) -> [OrphanedDeviceKey] {
        var seenPublicKeys = Set<String>()
        var result: [OrphanedDeviceKey] = []
        let candidates = vault.allPrimaryCredentials()
            .sorted { $0.id.uuidString < $1.id.uuidString }
        for (id, credential) in candidates {
            guard !pairedIDs.contains(id),
                  let identity = SSHDeviceIdentity(privateCredential: credential) else { continue }
            let publicKey = identity.publicKey
            guard seenPublicKeys.insert(publicKey).inserted else { continue }
            result.append(OrphanedDeviceKey(id: id, credential: credential, publicKey: publicKey))
        }
        return result
    }
}

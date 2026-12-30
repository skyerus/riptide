import Foundation
import Testing
@testable import RiptideCore

struct RemoteConnectionVaultTests {
    @Test func reinstallWithWipedUserDefaultsRestoresProfilesVoicesOrderAndPinsFromVault() throws {
        let vault = InMemoryRemoteVault(syncMode: .iCloudKeychain)
        let wsStore = InMemoryWSMuxStore()

        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let key1 = SSHDeviceIdentity()
        let key2 = SSHDeviceIdentity()
        let key3 = SSHDeviceIdentity()

        let p1 = try #require(RemoteProfile(
            id: id1, kind: .hermes, name: "Main Hermes",
            address: "wss://riptide.example.com/mux", workspace: "/root/.hermes",
            mainSessionID: "main-1", wsMuxURL: "wss://riptide.example.com/mux", senderName: "Skye"
        ))
        let p2 = try #require(RemoteProfile(
            id: id2, kind: .hermes, name: "SABLE HOUSE",
            address: "wss://riptide.example.com/mux", workspace: "/root/.hermes/profiles/sable-house/workspace",
            mainSessionID: "main-2", wsMuxURL: "wss://riptide.example.com/mux", senderName: "Skye"
        ))
        let p3 = try #require(RemoteProfile(
            id: id3, kind: .openClaw, name: "Release Bot",
            address: "wss://openclaw.example.com/agent", workspace: "/srv/openclaw",
            mainSessionID: "main-3"
        ))
        let voice3 = try #require(NativeVoiceProfile(kind: .openClaw, address: "wss://openclaw.example.com/talk"))

        // Initial install saves pairings and credentials into vault.
        try vault.saveCredential(key1.privateCredential, id: id1, purpose: nil)
        try vault.saveCredential(key2.privateCredential, id: id2, purpose: nil)
        try vault.saveCredential(key3.privateCredential, id: id3, purpose: nil)
        try vault.saveCredential(String(repeating: "v", count: 40), id: id3, purpose: "voice")

        try vault.saveRecord(PersistedRemoteRecord(profile: p2, order: 1, pinned: false))
        try vault.saveRecord(PersistedRemoteRecord(profile: p1, order: 0, pinned: true))
        try vault.saveRecord(PersistedRemoteRecord(profile: p3, voice: voice3, order: 2, pinned: true))

        // Simulate delete + reinstall: UserDefaults is completely empty, Keychain vault survives.
        let reconciled = RemoteConnectionReconciler.reconcile(
            defaultsProfiles: [],
            defaultsVoices: [:],
            defaultsFavorites: [],
            vault: vault,
            wsMuxStore: wsStore
        )

        #expect(reconciled.restoredFromVault)
        #expect(reconciled.profiles.map(\.id) == [id1, id2, id3])
        #expect(reconciled.profiles.map(\.name) == ["Main Hermes", "SABLE HOUSE", "Release Bot"])
        #expect(reconciled.voices[id3] == voice3)
        #expect(reconciled.restoredPinnedIDs == [id1, id3])
        #expect(reconciled.orphanedDeviceKeys.isEmpty)
    }

    @Test func upgradeFromLegacyUserDefaultsBackfillsRecordsIntoVault() throws {
        let vault = InMemoryRemoteVault(syncMode: .iCloudKeychain)
        let wsStore = InMemoryWSMuxStore()

        let id = UUID()
        let identity = SSHDeviceIdentity()
        let profile = try #require(RemoteProfile(
            id: id, kind: .hermes, name: "Main Hermes",
            address: "wss://riptide.example.com/mux", workspace: "/root/.hermes",
            mainSessionID: "main-1", wsMuxURL: "wss://riptide.example.com/mux"
        ))
        // Pre-existing build only stored the credential in Keychain, not the profile record.
        try vault.saveCredential(identity.privateCredential, id: id, purpose: nil)

        let reconciled = RemoteConnectionReconciler.reconcile(
            defaultsProfiles: [profile],
            defaultsVoices: [:],
            defaultsFavorites: [id.uuidString],
            vault: vault,
            wsMuxStore: wsStore
        )

        #expect(!reconciled.restoredFromVault)
        #expect(reconciled.profiles == [profile])
        #expect(reconciled.recordsToPersist.count == 1)
        #expect(reconciled.recordsToPersist.first?.profile == profile)
        #expect(reconciled.recordsToPersist.first?.pinned == true)
        #expect(reconciled.recordsToPersist.first?.order == 0)
        #expect(reconciled.orphanedDeviceKeys.isEmpty)
    }

    @Test func vaultRecordsMissingCredentialsAreSkippedAndOrphanedEd25519KeysAreDetected() throws {
        let vault = InMemoryRemoteVault(syncMode: .deviceKeychain)
        let wsStore = InMemoryWSMuxStore()

        // Record without a Keychain credential should NOT create a broken profile.
        let brokenID = UUID()
        let broken = try #require(RemoteProfile(
            id: brokenID, kind: .hermes, name: "Broken",
            address: "wss://riptide.example.com/mux", workspace: "/root/.hermes",
            mainSessionID: "main-broken"
        ))
        try vault.saveRecord(PersistedRemoteRecord(profile: broken, order: 0))

        // Surviving orphaned Ed25519 key from a pre-vault build, plus a non-Ed25519 bearer token.
        let orphanID = UUID()
        let orphanKey = SSHDeviceIdentity()
        try vault.saveCredential(orphanKey.privateCredential, id: orphanID, purpose: nil)
        try vault.saveCredential("not-an-ed25519-key-" + String(repeating: "x", count: 40), id: UUID(), purpose: nil)

        let reconciled = RemoteConnectionReconciler.reconcile(
            defaultsProfiles: [],
            defaultsVoices: [:],
            defaultsFavorites: [],
            vault: vault,
            wsMuxStore: wsStore
        )

        #expect(reconciled.profiles.isEmpty)
        #expect(!reconciled.restoredFromVault)
        #expect(reconciled.orphanedDeviceKeys.count == 1)
        #expect(reconciled.orphanedDeviceKeys.first?.id == orphanID)
        #expect(reconciled.orphanedDeviceKeys.first?.publicKey == orphanKey.publicKey)
    }

    @Test func normalizedEndpointAcceptsHostOrWSSMuxURLAndRejectsInsecureSchemes() {
        #expect(RemoteConnectionRecovery.normalizedEndpoint("riptide.sablehouse.studio")?.absoluteString == "wss://riptide.sablehouse.studio/mux")
        #expect(RemoteConnectionRecovery.normalizedEndpoint("wss://riptide.sablehouse.studio")?.absoluteString == "wss://riptide.sablehouse.studio/mux")
        #expect(RemoteConnectionRecovery.normalizedEndpoint("wss://riptide.sablehouse.studio/mux")?.absoluteString == "wss://riptide.sablehouse.studio/mux")
        #expect(RemoteConnectionRecovery.normalizedEndpoint("http://riptide.sablehouse.studio/mux") == nil)
        #expect(RemoteConnectionRecovery.normalizedEndpoint("ws://riptide.sablehouse.studio/mux") == nil)
        #expect(RemoteConnectionRecovery.normalizedEndpoint("wss://user:pass@riptide.sablehouse.studio/mux") == nil)
        #expect(RemoteConnectionRecovery.normalizedEndpoint("") == nil)
    }

    @Test func discoverSignsChallengeRestoresProfilesAndMarksAlreadyConnected() async throws {
        let key1 = SSHDeviceIdentity()
        let key2 = SSHDeviceIdentity()
        let id1 = UUID()
        let id2 = UUID()

        let existingMain = try #require(RemoteProfile(
            kind: .hermes, name: "Main Hermes",
            address: "wss://riptide.example.com/mux", workspace: "/root/.hermes",
            mainSessionID: "main-1", wsMuxURL: "wss://riptide.example.com/mux"
        ))

        let stub = DiscoverStubTransport(
            hello: [
                "mux": "hello",
                "version": 1,
                "challenge": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                "discover": true,
                "wsMuxUrl": "wss://riptide.example.com/mux",
            ],
            responder: { req in
                guard req["mux"] as? String == "discover",
                      let reqID = req["id"] as? String,
                      let keys = req["keys"] as? [[String: String]] else { return nil }
                var found: [[String: Any]] = []
                for item in keys {
                    if item["publicKey"] == key1.publicKey, let sig = item["signature"], !sig.isEmpty {
                        found.append([
                            "publicKey": key1.publicKey,
                            "kind": "hermes",
                            "profile": "default",
                            "name": "Main Hermes",
                            "workspace": "/root/.hermes",
                            "mainSessionID": "main-1",
                            "sender": "Skye",
                        ])
                    } else if item["publicKey"] == key2.publicKey, let sig = item["signature"], !sig.isEmpty {
                        found.append([
                            "publicKey": key2.publicKey,
                            "kind": "hermes",
                            "profile": "sable-house",
                            "name": "SABLE HOUSE",
                            "workspace": "/root/.hermes/profiles/sable-house/workspace",
                            "mainSessionID": "main-2",
                            "sender": "Skye",
                        ])
                    }
                }
                return [
                    "mux": "discovered",
                    "id": reqID,
                    "wsMuxUrl": "wss://riptide.example.com/mux",
                    "profiles": found,
                ]
            }
        )

        let discovered = try await RemoteConnectionRecovery.discover(
            endpoint: "riptide.example.com",
            keys: [
                OrphanedDeviceKey(id: id1, credential: key1.privateCredential, publicKey: key1.publicKey),
                OrphanedDeviceKey(id: id2, credential: key2.privateCredential, publicKey: key2.publicKey),
            ],
            existingProfiles: [existingMain],
            transportFactory: { _ in stub }
        )

        #expect(discovered.count == 2)
        // New (not yet connected) profiles sort first.
        #expect(discovered[0].id == id2)
        #expect(discovered[0].profile.name == "SABLE HOUSE")
        #expect(discovered[0].profile.id == id2)
        #expect(discovered[0].profile.senderName == "Skye")
        #expect(!discovered[0].alreadyConnected)

        #expect(discovered[1].id == id1)
        #expect(discovered[1].profile.name == "Main Hermes")
        #expect(discovered[1].alreadyConnected)
    }

    @Test func discoverReportsUnsupportedHostWhenHelloOmitsDiscoverFlag() async throws {
        let key = SSHDeviceIdentity()
        let stub = DiscoverStubTransport(
            hello: [
                "mux": "hello",
                "version": 1,
                "challenge": "abcdef",
            ],
            responder: { _ in nil }
        )
        await #expect(throws: RemoteConnectionRecoveryError.unsupportedHost) {
            _ = try await RemoteConnectionRecovery.discover(
                endpoint: "wss://riptide.example.com/mux",
                keys: [OrphanedDeviceKey(id: UUID(), credential: key.privateCredential, publicKey: key.publicKey)],
                transportFactory: { _ in stub }
            )
        }
    }

    @Test func discoverRejectsCrossOriginWSMuxRedirectAndDetectsExistingSSHPinnedProfile() async throws {
        let keyNew = SSHDeviceIdentity()
        let keyPinned = SSHDeviceIdentity()
        let newID = UUID()
        let pinnedID = UUID()

        let existingSSHPinned = try #require(RemoteProfile(
            id: pinnedID,
            kind: .hermes,
            name: "Pinned Host",
            address: "ssh://root@riptide.example.com:22",
            workspace: "/root/.hermes",
            mainSessionID: "main-pinned",
            sshHostFingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        ))
        #expect(existingSSHPinned.sshHostFingerprint != nil)

        let stub = DiscoverStubTransport(
            hello: [
                "mux": "hello",
                "version": 1,
                "challenge": "fedcba9876543210",
                "discover": true,
                "wsMuxUrl": "wss://attacker.example.net/mux",
            ],
            responder: { req in
                guard req["mux"] as? String == "discover",
                      let reqID = req["id"] as? String else { return nil }
                return [
                    "mux": "discovered",
                    "id": reqID,
                    "wsMuxUrl": "wss://evil-reply.example.net/mux",
                    "profiles": [
                        [
                            "publicKey": keyNew.publicKey,
                            "kind": "hermes",
                            "profile": "new-profile",
                            "name": "New Agent",
                            "workspace": "/root/.hermes/profiles/new",
                            "mainSessionID": "main-new",
                        ],
                        [
                            "publicKey": keyPinned.publicKey,
                            "kind": "hermes",
                            "profile": "default",
                            "name": "Pinned Host",
                            "workspace": "/root/.hermes",
                            "mainSessionID": "main-pinned",
                        ],
                    ],
                ]
            }
        )

        let discovered = try await RemoteConnectionRecovery.discover(
            endpoint: "riptide.example.com",
            keys: [
                OrphanedDeviceKey(id: newID, credential: keyNew.privateCredential, publicKey: keyNew.publicKey),
                OrphanedDeviceKey(id: pinnedID, credential: keyPinned.privateCredential, publicKey: keyPinned.publicKey),
            ],
            existingProfiles: [existingSSHPinned],
            transportFactory: { _ in stub }
        )

        #expect(discovered.count == 2)
        let recoveredNew = try #require(discovered.first(where: { $0.id == newID }))
        let recoveredPinned = try #require(discovered.first(where: { $0.id == pinnedID }))

        // Cross-origin wsMuxUrl in both hello & discovered replies MUST be ignored in favor of the user-entered origin.
        #expect(recoveredNew.profile.wsMuxURL == "wss://riptide.example.com/mux")
        #expect(recoveredNew.profile.address == "wss://riptide.example.com/mux")
        #expect(!recoveredNew.alreadyConnected)

        // Existing SSH-host-key-pinned profile MUST be recognized as alreadyConnected rather than overwritten.
        #expect(recoveredPinned.alreadyConnected)
        #expect(recoveredPinned.profile.wsMuxURL == "wss://riptide.example.com/mux")
    }
}

private final class InMemoryRemoteVault: RemoteConnectionVaultStore, @unchecked Sendable {
    let syncMode: RemoteConnectionVaultSyncMode
    private let lock = NSLock()
    private var records: [UUID: PersistedRemoteRecord] = [:]
    private var credentials: [String: String] = [:]

    init(syncMode: RemoteConnectionVaultSyncMode) {
        self.syncMode = syncMode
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
                      let uuid = UUID(uuidString: String(key.dropLast(2))) else { return nil }
                return (uuid, value)
            }
        }
    }
}

private final class InMemoryWSMuxStore: SSHHostWSMuxStore, @unchecked Sendable {
    func url(for hostKey: SSHHostKey) -> URL? { nil }
    func setURL(_ url: URL?, for hostKey: SSHHostKey) {}
}

private actor DiscoverStubTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let responder: @Sendable ([String: Any]) -> [String: Any]?

    init(hello: [String: Any], responder: @escaping @Sendable ([String: Any]) -> [String: Any]?) {
        self.responder = responder
        let (stream, cont) = AsyncThrowingStream<Data, any Error>.makeStream()
        incoming = stream
        continuation = cont
        if let data = try? JSONSerialization.data(withJSONObject: hello) {
            cont.yield(data)
        }
    }

    func send(_ message: Data) async throws {
        guard let obj = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let reply = responder(obj),
              let encoded = try? JSONSerialization.data(withJSONObject: reply) else { return }
        continuation.yield(encoded)
    }

    func close() async {
        continuation.finish()
    }
}

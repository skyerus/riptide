import Foundation
import Testing
@testable import RiptideCore

struct NotificationReplyPreloadTests {
    @Test func prepareRoutePersistsKeyInCredentialStoreAndNeverWritesPrivateKeyToDisk() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "notif-reply-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let creds = InMemoryNotificationReplyCredentialStore()
        let store = NotificationReplyStore(root: root, credentials: creds)
        let profile = try #require(RemoteProfile(
            kind: .hermes,
            name: "Hermes",
            address: "wss://riptide.example.test/mux",
            workspace: "/root/.hermes",
            mainSessionID: "main-1",
            wsMuxURL: "wss://riptide.example.test/mux"
        ))

        let pubKey1 = try store.prepareRoute(for: profile)
        #expect(pubKey1.hasPrefix("ssh-ed25519 "))

        // Private key must live exclusively in the credential store.
        let storedCredential = try #require(creds.readCredential(for: profile.id))
        let identity = try #require(SSHDeviceIdentity(privateCredential: storedCredential))
        #expect(identity.publicKey == pubKey1)

        // Verify route.json on disk contains ONLY public route metadata and ZERO private key material.
        let routeFile = root.appending(path: profile.id.uuidString).appending(path: "route.json")
        let rawBytes = try Data(contentsOf: routeFile)
        let rawJSON = try #require(String(data: rawBytes, encoding: .utf8))
        #expect(!rawJSON.contains(storedCredential))
        #expect(!rawJSON.contains("\"credential\""))
        let obj = try #require(JSONSerialization.jsonObject(with: rawBytes) as? [String: Any])
        #expect(obj["credential"] == nil)
        #expect(obj["profile"] != nil)

        // Re-running prepareRoute reuses the exact same Ed25519 key (no orphaned pubkeys).
        let pubKey2 = try store.prepareRoute(for: profile)
        #expect(pubKey2 == pubKey1)
        #expect(store.route(for: profile.id)?.credential == storedCredential)

        // Saved reply reads cleanly and removeWorkspace deletes both disk metadata and Keychain key.
        let locator = try #require(NotificationReplyLocator(
            workspace: profile.id.uuidString,
            chat: "main-1",
            eventID: "evt-1"
        ))
        try store.save("Full notification reply", for: locator)
        #expect(store.read(locator) == "Full notification reply")

        store.removeWorkspace(profile.id)
        #expect(creds.readCredential(for: profile.id) == nil)
        #expect(store.route(for: profile.id) == nil)
        #expect(store.read(locator) == nil)
        #expect(!FileManager.default.fileExists(atPath: routeFile.path))
    }

    @Test func legacyCachesPlaintextRouteMigratesIntoCredentialStoreAndScrubsDisk() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "notif-migrate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }

        let appSupportRoot = base.appending(path: "ApplicationSupport")
        let legacyCachesRoot = base.appending(path: "Caches")
        let creds = InMemoryNotificationReplyCredentialStore()
        let store = NotificationReplyStore(
            root: appSupportRoot,
            credentials: creds,
            legacyCachesRoot: legacyCachesRoot
        )

        let profile = try #require(RemoteProfile(
            kind: .hermes,
            name: "Hermes",
            address: "wss://riptide.example.test/mux",
            workspace: "/root/.hermes",
            mainSessionID: "main-1",
            wsMuxURL: "wss://riptide.example.test/mux"
        ))
        let legacyIdentity = SSHDeviceIdentity()

        struct LegacyPayload: Encodable {
            let profile: RemoteProfile
            let credential: String
        }
        let legacyDir = legacyCachesRoot.appending(path: profile.id.uuidString)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyFile = legacyDir.appending(path: "route.json")
        try JSONEncoder().encode(
            LegacyPayload(profile: profile, credential: legacyIdentity.privateCredential)
        ).write(to: legacyFile)

        // Reading or preparing the route migrates the key into the credential store, writes
        // a key-free route.json under Application Support, and removes the legacy Caches file.
        let migratedPubKey = try store.prepareRoute(for: profile)
        #expect(migratedPubKey == legacyIdentity.publicKey)
        #expect(creds.readCredential(for: profile.id) == legacyIdentity.privateCredential)
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path))

        let newRouteFile = appSupportRoot.appending(path: profile.id.uuidString).appending(path: "route.json")
        let newRaw = try String(contentsOf: newRouteFile, encoding: .utf8)
        #expect(!newRaw.contains(legacyIdentity.privateCredential))
        #expect(!newRaw.contains("\"credential\""))
    }
}

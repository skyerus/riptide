import CryptoKit
import Foundation
import Security

public struct NotificationReplyLocator: Codable, Equatable, Sendable {
    public let workspace: UUID
    public let chat: String
    public let eventID: String

    public init?(workspace: String, chat: String, eventID: String) {
        guard let workspace = UUID(uuidString: workspace),
              chat.wholeMatch(of: /[A-Za-z0-9._:-]{1,240}/) != nil,
              eventID.wholeMatch(of: /[A-Za-z0-9._:-]{1,160}/) != nil else { return nil }
        self.workspace = workspace
        self.chat = chat
        self.eventID = eventID
    }
}

/// Storage seam for device-local notification reply Ed25519 private keys so production
/// stores them exclusively in Keychain while unit tests use an isolated in-memory store.
public protocol NotificationReplyCredentialStore: Sendable {
    func readCredential(for workspace: UUID) -> String?
    func saveCredential(_ credential: String, for workspace: UUID) throws
    func removeCredential(for workspace: UUID)
}

public enum NotificationReplyKeychainError: LocalizedError, Equatable, Sendable {
    case keychainFailure(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let status):
            "Could not save notification reply key in Keychain (OSStatus \(status))."
        }
    }
}

/// Keychain-backed storage shared exclusively between the main Riptide app and
/// `RiptideNotificationService` via the dedicated `notification-reply` Keychain access group.
public struct KeychainNotificationReplyCredentialStore: NotificationReplyCredentialStore, Sendable {
    public static let service = "app.riptide.client.notification-reply.v1"
    public static let sharedAccessGroupSuffix = "app.riptide.client.notification-reply"

    private let accessGroup: String?

    public init(accessGroup: String? = KeychainNotificationReplyCredentialStore.defaultSharedAccessGroup) {
        self.accessGroup = accessGroup
    }

    /// Resolves `<AppIdentifierPrefix>app.riptide.client.notification-reply` at runtime by inspecting
    /// the team prefix from the target's default Keychain access group.
    public static let defaultSharedAccessGroup: String? = resolveAccessGroup(suffix: sharedAccessGroupSuffix)

    private static func resolveAccessGroup(suffix: String) -> String? {
        let probeService = "app.riptide.client.access-group-probe"
        let probeAccount = "prefix"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: probeService,
            kSecAttrAccount as String: probeAccount,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
        ]
        var item: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = Data([0])
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, &item)
        }
        guard status == errSecSuccess,
              let attrs = item as? [String: Any],
              let defaultGroup = attrs[kSecAttrAccessGroup as String] as? String,
              let dotIndex = defaultGroup.firstIndex(of: ".") else {
            return nil
        }
        let prefix = defaultGroup[...dotIndex]
        return "\(prefix)\(suffix)"
    }

    private func baseQuery(for workspace: UUID) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: workspace.uuidString,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    public func readCredential(for workspace: UUID) -> String? {
        var query = baseQuery(for: workspace)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func saveCredential(_ credential: String, for workspace: UUID) throws {
        let data = Data(credential.utf8)
        let key = baseQuery(for: workspace)
        var attributes = key
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(
                key as CFDictionary,
                [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ] as CFDictionary
            )
        }
        guard status == errSecSuccess else {
            throw NotificationReplyKeychainError.keychainFailure(status)
        }
    }

    public func removeCredential(for workspace: UUID) {
        _ = SecItemDelete(baseQuery(for: workspace) as CFDictionary)
    }
}

/// Thread-safe in-memory credential store for deterministic unit testing without touching login Keychain.
public final class InMemoryNotificationReplyCredentialStore: NotificationReplyCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: String] = [:]

    public init(initial: [UUID: String] = [:]) {
        self.storage = initial
    }

    public func readCredential(for workspace: UUID) -> String? {
        lock.withLock { storage[workspace] }
    }

    public func saveCredential(_ credential: String, for workspace: UUID) throws {
        lock.withLock { storage[workspace] = credential }
    }

    public func removeCredential(for workspace: UUID) {
        _ = lock.withLock { storage.removeValue(forKey: workspace) }
    }
}

/// A device-local store shared by the app and its notification service extension.
/// Route metadata lives under `Library/Application Support/` (never purgeable `Library/Caches/`),
/// and the Ed25519 private key lives exclusively in Keychain (never in `route.json`).
public struct NotificationReplyStore: Sendable {
    public static let appGroup = "group.app.riptide.client"

    /// Public route metadata persisted in `route.json` — intentionally contains NO private key bytes.
    struct StoredRoute: Codable, Equatable, Sendable {
        let profile: RemoteProfile
    }

    /// Legacy v1 format that previously embedded `credential` in plaintext `route.json`.
    private struct LegacyStoredRoute: Decodable {
        let profile: RemoteProfile
        let credential: String?
    }

    struct Route: Equatable, Sendable {
        let profile: RemoteProfile
        let credential: String
    }

    private struct Reply: Codable {
        let locator: NotificationReplyLocator
        let text: String
    }

    private let root: URL
    private let legacyCachesRoot: URL?
    private let credentials: any NotificationReplyCredentialStore
    private let sizeLimit = 2 * 1024 * 1024
    private let replyLimit = 8
    private let lifetime: TimeInterval = 24 * 60 * 60

    public init(
        root: URL,
        credentials: any NotificationReplyCredentialStore = KeychainNotificationReplyCredentialStore(),
        legacyCachesRoot: URL? = nil
    ) {
        self.root = root
        self.credentials = credentials
        self.legacyCachesRoot = legacyCachesRoot
    }

    public static var shared: Self? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup).map {
            Self(
                root: $0.appending(path: "Library/Application Support/NotificationReplies-v1"),
                credentials: KeychainNotificationReplyCredentialStore(),
                legacyCachesRoot: $0.appending(path: "Library/Caches/NotificationReplies-v1")
            )
        }
    }

    /// This key has its own server-enforced reply-only command over WSS mux (or legacy SSH).
    public func prepareRoute(for profile: RemoteProfile) throws -> String {
        guard profile.kind == .hermes, profile.isMuxPaired else { throw URLError(.unsupportedURL) }
        var routedProfile = profile
        if routedProfile.wsMuxURL == nil, let resolved = profile.resolvedWSMuxURL() {
            routedProfile.updateWSMuxURL(resolved.absoluteString)
        }
        let existing = route(for: routedProfile.id)
        let existingKeychainCredential = credentials.readCredential(for: routedProfile.id)
        let identity = existing.flatMap { SSHDeviceIdentity(privateCredential: $0.credential) }
            ?? existingKeychainCredential.flatMap(SSHDeviceIdentity.init(privateCredential:))
            ?? SSHDeviceIdentity()

        if existingKeychainCredential != identity.privateCredential {
            try credentials.saveCredential(identity.privateCredential, for: routedProfile.id)
        }

        let desiredStored = StoredRoute(profile: routedProfile)
        let currentStored = readStoredRouteMetadata(at: routeURL(routedProfile.id))
        let fileHasLegacyPlaintextKey = fileContainsPlaintextCredential(at: routeURL(routedProfile.id))
        if currentStored != desiredStored || fileHasLegacyPlaintextKey {
            try writeStoredRoute(desiredStored, for: routedProfile.id)
        }
        cleanupLegacyCachesDirectory(for: routedProfile.id)
        return identity.publicKey
    }

    func route(for workspace: UUID) -> Route? {
        if let profile = readStoredRouteMetadata(at: routeURL(workspace))?.profile,
           profile.id == workspace {
            if let credential = credentials.readCredential(for: workspace),
               SSHDeviceIdentity(privateCredential: credential) != nil {
                // Scrub any legacy plaintext key still lingering in route.json.
                if fileContainsPlaintextCredential(at: routeURL(workspace)) {
                    try? writeStoredRoute(StoredRoute(profile: profile), for: workspace)
                }
                return Route(profile: profile, credential: credential)
            }
            // Migrate a legacy plaintext credential embedded inside Application Support route.json.
            if let legacy = readLegacyRoute(at: routeURL(workspace)),
               legacy.profile.id == workspace,
               let legacyCred = legacy.credential,
               SSHDeviceIdentity(privateCredential: legacyCred) != nil {
                if (try? credentials.saveCredential(legacyCred, for: workspace)) != nil {
                    try? writeStoredRoute(StoredRoute(profile: legacy.profile), for: workspace)
                }
                return Route(profile: legacy.profile, credential: legacyCred)
            }
        }

        // Transparently migrate routes from the pre-hardening Library/Caches directory.
        if let legacyRoot = legacyCachesRoot {
            let legacyFile = legacyRoot.appending(path: workspace.uuidString).appending(path: "route.json")
            if let legacy = readLegacyRoute(at: legacyFile), legacy.profile.id == workspace {
                let credential = credentials.readCredential(for: workspace) ?? legacy.credential
                if let credential, SSHDeviceIdentity(privateCredential: credential) != nil {
                    if (try? credentials.saveCredential(credential, for: workspace)) != nil {
                        try? writeStoredRoute(StoredRoute(profile: legacy.profile), for: workspace)
                        cleanupLegacyCachesDirectory(for: workspace)
                    }
                    return Route(profile: legacy.profile, credential: credential)
                }
            }
        }

        return nil
    }

    public func removeWorkspace(_ workspace: UUID) {
        credentials.removeCredential(for: workspace)
        try? FileManager.default.removeItem(at: directory(workspace))
        cleanupLegacyCachesDirectory(for: workspace)
    }

    public func read(_ locator: NotificationReplyLocator) -> String? {
        guard route(for: locator.workspace) != nil else { return nil }
        let file = replyURL(locator)
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let written = values.contentModificationDate, Date().timeIntervalSince(written) <= lifetime,
              let size = values.fileSize, size <= sizeLimit,
              let data = try? Data(contentsOf: file),
              let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.locator == locator else { return nil }
        return reply.text
    }

    @discardableResult
    public func download(_ locator: NotificationReplyLocator) async throws -> String? {
        guard let route = route(for: locator.workspace) else { return nil }
        let text = try await route.profile.notificationReply(locator, credential: route.credential)
        try Task.checkCancellation()
        guard self.route(for: locator.workspace)?.credential == route.credential else { return nil }
        try save(text, for: locator)
        return text
    }

    func save(_ text: String, for locator: NotificationReplyLocator) throws {
        let data = try JSONEncoder().encode(Reply(locator: locator, text: text))
        guard data.count <= sizeLimit, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let folder = directory(locator.workspace)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = replyURL(locator)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let key: Set<URLResourceKey> = [.contentModificationDateKey]
        let entries = try FileManager.default.contentsOfDirectory(at: folder,
                                                                    includingPropertiesForKeys: Array(key))
        let others = entries.filter { $0 != file && $0.pathExtension == "reply" }.sorted {
            ((try? $0.resourceValues(forKeys: key).contentModificationDate) ?? .distantPast) >
            ((try? $1.resourceValues(forKeys: key).contentModificationDate) ?? .distantPast)
        }
        for old in others.dropFirst(replyLimit - 1) { try? FileManager.default.removeItem(at: old) }
    }

    private func writeStoredRoute(_ stored: StoredRoute, for workspace: UUID) throws {
        let folder = directory(workspace)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(stored).write(
            to: routeURL(workspace),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    private func readStoredRouteMetadata(at url: URL) -> StoredRoute? {
        guard let data = try? Data(contentsOf: url), data.count <= 16_384,
              let route = try? JSONDecoder().decode(StoredRoute.self, from: data) else { return nil }
        return route
    }

    private func readLegacyRoute(at url: URL) -> LegacyStoredRoute? {
        guard let data = try? Data(contentsOf: url), data.count <= 16_384,
              let route = try? JSONDecoder().decode(LegacyStoredRoute.self, from: data) else { return nil }
        return route
    }

    private func fileContainsPlaintextCredential(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), data.count <= 16_384,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["credential"] != nil
    }

    private func cleanupLegacyCachesDirectory(for workspace: UUID) {
        guard let legacyRoot = legacyCachesRoot else { return }
        try? FileManager.default.removeItem(at: legacyRoot.appending(path: workspace.uuidString))
    }

    private func directory(_ workspace: UUID) -> URL { root.appending(path: workspace.uuidString) }
    private func routeURL(_ workspace: UUID) -> URL { directory(workspace).appending(path: "route.json") }

    private func replyURL(_ locator: NotificationReplyLocator) -> URL {
        let key = SHA256.hash(data: Data("\(locator.chat)\n\(locator.eventID)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return directory(locator.workspace).appending(path: key + ".reply")
    }
}

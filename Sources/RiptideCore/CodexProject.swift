import Foundation

public struct CodexProject: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let roots: [String]

    init?(_ response: JSON?) {
        guard let id = response?["id"]?.string, !id.isEmpty, id.utf8.count <= 256,
              !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let name = response?["name"]?.string, !name.isEmpty,
              let roots = response?["roots"]?.array else { return nil }
        let paths = roots.compactMap { $0["path"]?.string.flatMap(Self.validPath) }
        guard paths.count == roots.count else { return nil }
        self.id = id
        self.name = name
        self.roots = paths
    }

    public static func validPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 4_096,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return path
    }

    static func directoryPath(_ path: String) -> String? {
        guard let path = validPath(path.trimmingCharacters(in: .whitespacesAndNewlines)),
              path != "/", !path.contains("\\"),
              path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy(validDirectoryName)
        else { return nil }
        return path
    }

    static func validDirectoryName(_ name: some StringProtocol) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") &&
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public static func validName(_ name: String) -> String? { RemoteProfile.validDisplayName(name) }
}

/// A single authenticated App Server connection shared by its Codex projects.
public struct CodexRemoteHost: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let address: String
    public let accountFingerprint: String
    public let sshHostFingerprint: String?

    public init?(id: UUID = UUID(), name: String, address: String, accountFingerprint: String,
                 sshHostFingerprint: String? = nil) {
        guard let name = RemoteProfile.validDisplayName(name), !accountFingerprint.isEmpty else { return nil }
        if let sshHostFingerprint {
            guard let endpoint = RemotePairingFields.sshEndpoint(address),
                  let pin = RemotePairingFields.sshFingerprint(sshHostFingerprint) else { return nil }
            self.address = endpoint.url.absoluteString
            self.sshHostFingerprint = pin
        } else {
            guard let url = RemoteProfile.secureURL(address) else { return nil }
            self.address = url.absoluteString
            self.sshHostFingerprint = nil
        }
        self.id = id
        self.name = name
        self.accountFingerprint = accountFingerprint
    }
}

public struct CodexProjectCatalog: Sendable {
    public let accountFingerprint: String
    public let projects: [CodexProject]
}

/// Project operations only. Project selection creates a separate, explicitly scoped chat endpoint.
public struct CodexProjectEndpoint: Sendable {
    private let accountFingerprint: String?
    private let transport: @Sendable () -> any JSONMessageTransport

    public init?(address: String, bearer: String, accountFingerprint: String? = nil, sshHostFingerprint: String? = nil) {
        guard let connection = CodexConnectionTransport(address: address, sshHostFingerprint: sshHostFingerprint,
                                                         credential: bearer) else { return nil }
        self.init(accountFingerprint: accountFingerprint) { connection.makeChatTransport(maximumMessageSize: 1_024 * 1_024) }
    }

    #if DEBUG
    public init?(fixtureAddress: String, bearer: String, environment: [String: String], accountFingerprint: String?) {
        guard let url = Self.fixtureURL(address: fixtureAddress, environment: environment),
              RemoteProfile.validBearer(bearer) else { return nil }
        self.init(accountFingerprint: accountFingerprint) { RemoteWebSocketTransport(url: url, bearer: bearer) }
    }

    static func fixtureURL(address: String, environment: [String: String]) -> URL? {
        guard RemoteProfile.secureURL(address)?.absoluteString == "wss://codex-projects.example.invalid",
              environment["RIPTIDE_FIXTURE_NAMESPACE"].flatMap(UUID.init(uuidString:)) != nil,
              let endpoint = environment["RIPTIDE_PROJECTS_FIXTURE_URL"], let url = URL(string: endpoint),
              url.scheme == "ws", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil, url.fragment == nil else { return nil }
        return url
    }
    #endif

    init(accountFingerprint: String?, transport: @escaping @Sendable () -> any JSONMessageTransport) {
        self.accountFingerprint = accountFingerprint
        self.transport = transport
    }

    public func catalog() async throws -> CodexProjectCatalog {
        try await perform { try await $0.projectCatalog() }
    }

    public func add(name: String, folder: String, idempotencyKey: UUID) async throws -> CodexProject {
        try await perform { try await $0.addProject(name: name, folder: folder, idempotencyKey: idempotencyKey) }
    }

    public func subfolders(in root: String, components: [String]) async throws -> [String] {
        try await perform { try await $0.projectSubfolders(root: root, components: components) }
    }

    public func rename(_ project: CodexProject, to name: String) async throws -> CodexProject {
        try await perform { try await $0.renameProject(project.id, name: name) }
    }

    public func remove(_ project: CodexProject) async throws {
        try await perform { try await $0.removeProject(project.id) }
    }

    private func perform<T: Sendable>(_ operation: (CodexLiveClient) async throws -> T) async throws -> T {
        let transport = transport()
        let client = CodexLiveClient(transport: transport, workspace: nil, accountFingerprint: accountFingerprint)
        do {
            let result = try await operation(client)
            await client.close()
            await transport.close()
            return result
        } catch {
            await client.close()
            await transport.close()
            throw error
        }
    }
}

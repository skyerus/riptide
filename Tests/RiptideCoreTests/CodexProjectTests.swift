import Foundation
import Testing
@testable import RiptideCore

struct CodexProjectTests {
    private static let account: JSON = ["account": ["type": "chatgpt"],
                                       "workspaceRouting": ["chatgptAccountId": "fixture-account"]]

    @Test func listsNativeProjectNamesAcrossPages() async throws {
        let endpoint = CodexProjectEndpoint(accountFingerprint: nil) {
            ProjectScript { method, params in
                switch method {
                case "account/read": Self.account
                case "project/list":
                    if params["cursor"] == "second" {
                        ["data": .array([Self.project("r2", name: "Folderless", roots: [])])]
                    } else {
                        ["data": .array([Self.project("r1", name: "Workspace in Codex", roots: ["/studio"])]),
                         "nextCursor": "second"]
                    }
                default: nil
                }
            }
        }
        let catalog = try await endpoint.catalog()
        #expect(catalog.projects.map(\.name) == ["Workspace in Codex", "Folderless"])
        #expect(catalog.projects.map(\.roots) == [["/studio"], []])
        #expect(!catalog.accountFingerprint.isEmpty)
    }

    @Test func distinguishesTheOlderProtocolFromAccountErrors() async throws {
        let oldEndpoint = CodexProjectEndpoint(accountFingerprint: nil) {
            ProjectScript { method, _ in
                #expect(method == "account/read" || method == "project/list")
                if method == "account/read" { return Self.account }
                throw ProjectScript.Refusal(code: -32600, message: "Invalid request: unknown variant `project/list`, expected one of …")
            }
        }
        await #expect(throws: CodexLiveError.projectCatalogUnavailable) { try await oldEndpoint.catalog() }

        let changedEndpoint = CodexProjectEndpoint(accountFingerprint: "different-account") {
            ProjectScript { method, _ in
                #expect(method == "account/read")
                return Self.account
            }
        }
        await #expect(throws: CodexLiveError.accountChanged) { try await changedEndpoint.catalog() }
    }

    @Test func startsAndOpensThreadsByProjectMembership() async throws {
        let own = Self.thread("own", project: "r1", cwd: "/studio/worktree")
        let other = Self.thread("other", project: "r2", cwd: "/studio")
        let created = Self.thread("new", project: "r1", cwd: "/renamed-studio")
        let transport = ProjectScript { method, params in
            switch method {
            case "account/read": return Self.account
            case "thread/list":
                #expect(params["projectId"] == "r1")
                #expect(params["currentAccountOnly"] == .boolean(true))
                #expect(params["cwd"] == nil)
                return ["data": .array([own, other])]
            case "project/read":
                #expect(params["projectId"] == "r1")
                return ["project": Self.project("r1", name: "Studio", roots: ["/renamed-studio"])]
            case "thread/start":
                #expect(params["projectId"] == "r1")
                #expect(params["cwd"] == "/renamed-studio")
                return ["thread": created]
            case "thread/read":
                return ["thread": params["threadId"] == "own" ? own : other]
            case "thread/resume":
                #expect(params["threadId"] == "own")
                return ["thread": own]
            case "thread/turns/list":
                #expect(params["threadId"] == "own")
                return ["data": .array([])]
            default: return nil
            }
        }
        let listing = CodexLiveClient(transport: transport, workspace: "/studio", projectID: "r1")
        #expect(try await listing.listSavedChats().map(\.id) == ["own"])
        #expect(try await listing.createSavedChat().id == "new")
        await #expect(throws: CodexLiveError.wrongWorkspace) { try await listing.latestReply(in: "other") }
        await listing.close()

        let opener = CodexLiveClient(transport: ProjectScript { method, params in
            switch method {
            case "thread/read", "thread/resume":
                #expect(params["threadId"] == "own")
                return ["thread": own]
            case "thread/turns/list": return ["data": .array([])]
            default: return nil
            }
        }, workspace: "/studio", projectID: "r1")
        #expect(try await opener.openSavedChat("own").turns.isEmpty)
        await opener.close()
    }

    @Test func browsesOnlyWithinTheSelectedFolderAndRefusesSymlinks() async throws {
        let endpoint = CodexProjectEndpoint(accountFingerprint: nil) {
            ProjectScript { method, params in
                switch method {
                case "account/read": return Self.account
                case "fs/getMetadata":
                    #expect(params["path"] == "/studio" || params["path"] == "/studio/link")
                    return ["isDirectory": .boolean(true), "isSymlink": .boolean(params["path"] == "/studio/link")]
                case "fs/readDirectory":
                    #expect(params["path"] == "/studio")
                    return ["entries": .array([
                        ["fileName": "project", "isDirectory": .boolean(true)],
                        ["fileName": "../private", "isDirectory": .boolean(true)],
                        ["fileName": ".hidden", "isDirectory": .boolean(true)],
                        ["fileName": "file", "isDirectory": .boolean(false)]
                    ])]
                default: return nil
                }
            }
        }
        #expect(try await endpoint.subfolders(in: "/studio", components: []) == ["project"])
        await #expect(throws: CodexLiveError.self) { try await endpoint.subfolders(in: "/studio", components: ["link"]) }
        await #expect(throws: CodexLiveError.self) { try await endpoint.subfolders(in: "/studio", components: [".."]) }
        await #expect(throws: CodexLiveError.self) { try await endpoint.subfolders(in: "/", components: []) }
    }

    @Test func legacyMetadataKeepsItsIdentityAndWorkspace() throws {
        let json = """
        {"id":"6EF319FD-22BF-49A4-9DD9-A9BF3077E774","kind":"codex","name":"Original",
        "address":"wss://example.net","workspace":"/original","accountFingerprint":"paired"}
        """
        let legacy = try JSONDecoder().decode(RemoteProfile.self, from: Data(json.utf8))
        #expect(legacy.id.uuidString == "6EF319FD-22BF-49A4-9DD9-A9BF3077E774")
        #expect(legacy.workspace == "/original")
        #expect(legacy.accountFingerprint == "paired")
        #expect(legacy.codexHostID == nil)
        #expect(legacy.codexProjectID == nil)
    }

    private static func project(_ id: String, name: String, roots: [String]) -> JSON {
        ["id": .string(id), "name": .string(name), "roots": .array(roots.map { ["path": .string($0)] })]
    }

    private static func thread(_ id: String, project: String, cwd: String) -> JSON {
        ["id": .string(id), "name": .string(id), "projectId": .string(project), "cwd": .string(cwd),
         "status": ["type": "idle"]]
    }
}

private struct ProjectScript: JSONMessageTransport {
    struct Refusal: Error {
        let code: Int
        let message: String
    }

    let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let script: @Sendable (String, JSON) throws -> JSON?

    init(_ script: @escaping @Sendable (String, JSON) throws -> JSON?) {
        (incoming, output) = AsyncThrowingStream.makeStream()
        self.script = script
    }

    func send(_ message: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: message)
        guard let id = request["id"], let method = request["method"]?.string else { return }
        let response: JSON
        do {
            let result: JSON
            if method == "initialize" { result = [:] }
            else {
                let scripted = try script(method, request["params"] ?? [:])
                result = try #require(scripted)
            }
            response = ["id": id, "result": result]
        } catch let error as Refusal {
            response = ["id": id, "error": ["code": .integer(error.code), "message": .string(error.message)]]
        }
        output.yield(try JSONEncoder().encode(response))
    }

    func close() async { output.finish() }
}

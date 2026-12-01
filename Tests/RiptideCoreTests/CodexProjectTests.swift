import Foundation
import Synchronization
import Testing
@testable import RiptideCore

struct CodexProjectTests {
    private static let account: JSON = ["account": ["type": "chatgpt"],
                                       "workspaceRouting": ["chatgptAccountId": "fixture-account"]]

    @Test func preservesNativeProjectPositionAcrossPages() async throws {
        let endpoint = CodexProjectEndpoint(accountFingerprint: nil) {
            ProjectScript { method, params in
                switch method {
                case "account/read": return Self.account
                case "project/list":
                    #expect(params["sortKey"] == "position")
                    #expect(params["sortDirection"] == "asc")
                    if params["cursor"] == "1|r9" {
                        return ["data": .array([Self.project("r1", name: "Folderless", roots: []),
                                                Self.project("r2", name: "Another folderless project", roots: [])])]
                    } else {
                        return ["data": .array([Self.project("r9", name: "Workspace in Codex", roots: ["/studio"])]),
                                "nextCursor": "1|r9"]
                    }
                default: return nil
                }
            }
        }
        let catalog = try await endpoint.catalog()
        #expect(catalog.projects.map(\.id) == ["r9", "r1", "r2"])
        #expect(catalog.projects.map(\.name) == ["Workspace in Codex", "Folderless", "Another folderless project"])
        #expect(catalog.projects.map(\.roots) == [["/studio"], [], []])
        #expect(!catalog.accountFingerprint.isEmpty)
    }

    @Test func restartsPaginationWhenCodexReportsAProjectChange() async throws {
        let requests = Mutex(0)
        let before = Self.project("before", name: "First", roots: ["/first"])
        let after = Self.project("after", name: "Second", roots: ["/second"])
        let endpoint = CodexProjectEndpoint(accountFingerprint: nil) {
            ProjectScript(projectChangeBeforeCursor: "stale-page") { method, params in
                if method == "account/read" { return Self.account }
                #expect(method == "project/list")
                let request = requests.withLock { count in
                    count += 1
                    return count
                }
                switch request {
                case 1: return ["data": .array([before]), "nextCursor": "stale-page"]
                case 2:
                    #expect(params["cursor"] == "stale-page")
                    return ["data": .array([before])]
                default:
                    #expect(params["cursor"] == nil)
                    return ["data": .array([after, before])]
                }
            }
        }
        let catalog = try await endpoint.catalog()
        #expect(catalog.projects.map(\.id) == ["after", "before"])
        #expect(requests.withLock { $0 } == 3)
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

    @Test(arguments: ["initialize", "account/read"])
    func listsProjectChatsAfterStartupAccountNotification(before method: String) async throws {
        let fingerprint = try await pairedFingerprint()
        let transport = ProjectScript(notifyBefore: [method: "workspaceRoutingReady"]) { method, _ in
            switch method {
            case "account/read": Self.account
            case "project/read": ["project": Self.project("r1", name: "Studio", roots: ["/studio"])]
            case "thread/list": ["data": .array([Self.thread("own", project: "r1", cwd: "/studio")])]
            default: nil
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/studio",
                                     accountFingerprint: fingerprint, projectID: "r1")
        #expect(try await client.listSavedChats().map(\.id) == ["own"])
        await client.close()
    }

    @Test func rejectsChangedAccountAfterStartupNotification() async throws {
        let fingerprint = try await pairedFingerprint()
        let transport = ProjectScript(notifyBefore: ["account/read": "workspaceRoutingReady"]) { method, _ in
            #expect(method == "account/read")
            return ["account": ["type": "chatgpt"], "workspaceRouting": ["chatgptAccountId": "different-account"]]
        }
        let client = CodexLiveClient(transport: transport, workspace: "/studio",
                                     accountFingerprint: fingerprint, projectID: "r1")
        await #expect(throws: CodexLiveError.accountChanged) { try await client.listSavedChats() }
    }

    @Test func rejectsOtherAccountNotificationsWhileVerifyingTheAccount() async throws {
        let fingerprint = try await pairedFingerprint()
        let transport = ProjectScript(notifyBefore: ["account/read": "logout"]) { method, _ in
            #expect(method == "account/read")
            return Self.account
        }
        let client = CodexLiveClient(transport: transport, workspace: "/studio",
                                     accountFingerprint: fingerprint, projectID: "r1")
        await #expect(throws: CodexLiveError.accountChanged) { try await client.listSavedChats() }
    }

    @Test func closesProjectChatConnectionOnAccountNotificationAfterVerification() async throws {
        let fingerprint = try await pairedFingerprint()
        let transport = ProjectScript(notifyBefore: ["thread/list": "workspaceRoutingReady"]) { method, _ in
            switch method {
            case "account/read": Self.account
            case "project/read": ["project": Self.project("r1", name: "Studio", roots: ["/studio"])]
            case "thread/list": ["data": .array([Self.thread("own", project: "r1", cwd: "/studio")])]
            default: nil
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/studio",
                                     accountFingerprint: fingerprint, projectID: "r1")
        await #expect(throws: CodexLiveError.accountChanged) { try await client.listSavedChats() }
    }

    private func pairedFingerprint() async throws -> String {
        let client = CodexLiveClient(transport: ProjectScript { method, _ in
            #expect(method == "account/read")
            return Self.account
        }, workspace: nil)
        let fingerprint = try await client.pairingFingerprint()
        await client.close()
        return fingerprint
    }

    @Test func startsAndOpensThreadsByProjectMembership() async throws {
        let own = Self.thread("own", project: "r1", cwd: "/studio/worktree")
        let other = Self.thread("other", project: "r2", cwd: "/studio")
        let created = Self.thread("new", project: "r1", cwd: "/renamed-studio")
        let transport = ProjectScript { method, params in
            switch method {
            case "account/read": return Self.account
            case "thread/list":
                #expect(params["currentAccountOnly"] == .boolean(true))
                if params["projectId"] == .null {
                    #expect(params["cwd"] == .array(["/renamed-studio"]))
                    return ["data": .array([])]
                }
                #expect(params["projectId"] == "r1")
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

    @Test func combinesProjectAndOlderChatsAcrossPagesAndKeepsPinnedOrder() async throws {
        let explicit = Self.thread("project", project: "r1", cwd: "/studio/worktree", updatedAt: 3)
        let older = Self.thread("older", project: .null, cwd: "/second-root", updatedAt: 5)
        let pinnedSection = JSON.string("01984de2-8f74-7c91-a3b2-5c5e937cf318")
        let missingAssignment = Self.thread("absent", project: nil, cwd: "/studio", updatedAt: 2)
        let another = Self.thread("another-project", project: "r2", cwd: "/studio", updatedAt: 8)
        let stale = Self.thread("old-root", project: .null, cwd: "/stale-root", updatedAt: 6)
        let child = Self.thread("child", project: .null, cwd: "/studio/child", updatedAt: 7)
        let fingerprint = try await pairedFingerprint()
        let transport = ProjectScript { method, params in
            switch method {
            case "account/read":
                return Self.account
            case "project/read":
                #expect(params["projectId"] == "r1")
                return ["project": Self.project("r1", name: "Studio", roots: ["/studio", "/second-root"])]
            case "threadSection/list":
                return ["data": .array([["id": pinnedSection]])]
            case "thread/search":
                return ["data": .array([older, another, stale, child, explicit, missingAssignment].map {
                    ["thread": $0, "snippet": "found"]
                })]
            case "thread/list":
                #expect(params["currentAccountOnly"] == .boolean(true))
                if params["sectionId"] == pinnedSection {
                    #expect(params["projectId"] == nil && params["cwd"] == nil)
                    #expect(params["sortKey"] == "section_position")
                    return ["data": .array([missingAssignment, another, explicit, older])]
                }
                if params["projectId"] == .null {
                    #expect(params["cwd"] == .array(["/second-root", "/studio"]))
                    if params["archived"] == .boolean(true) { return ["data": .array([older, another, stale])] }
                    if params["cursor"] == "next" { return ["data": .array([missingAssignment, child])] }
                    return ["data": .array([older, another, stale]), "nextCursor": "next"]
                }
                #expect(params["projectId"] == "r1" && params["cwd"] == nil)
                return ["data": .array([explicit])]
            default:
                return nil
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/stale-root",
                                     accountFingerprint: fingerprint, projectID: "r1")
        #expect(try await client.listSavedChats().map(\.id) == ["older", "project", "absent"])
        #expect(try await client.listSavedChats(maximumPages: 1).map(\.id) == ["older", "project"])
        #expect(try await client.listSavedChats(archived: true).map(\.id) == ["older", "project"])
        #expect(try await client.listPinnedChats()?.map(\.id) == ["absent", "project", "older"])
        #expect(try await client.searchSavedChats("query").map(\.id) == ["older", "project", "absent"])
        await client.close()
    }

    @Test func reopensAndRejoinsAnOlderChatWithoutAssigningItToAProject() async throws {
        let older = Self.thread("older", project: .null, cwd: "/second-root", active: true)
        let another = Self.thread("another-project", project: "r2", cwd: "/second-root", active: true)
        let outside = Self.thread("outside", project: nil, cwd: "/outside", active: true)
        let fingerprint = try await pairedFingerprint()
        let script: @Sendable (String, JSON) throws -> JSON? = { method, params in
            switch method {
            case "account/read":
                return Self.account
            case "project/read":
                return ["project": Self.project("r1", name: "Studio", roots: ["/studio", "/second-root"])]
            case "thread/list":
                #expect(params["currentAccountOnly"] == .boolean(true))
                return ["data": .array(params["projectId"] == .null ? [older, another, outside] : [])]
            case "thread/read":
                return ["thread": params["threadId"] == "older" ? older : another]
            case "thread/resume":
                #expect(params["threadId"] == "older" && params["projectId"] == nil)
                return ["thread": older]
            case "thread/turns/list":
                return ["data": .array([["id": "turn", "status": "inProgress", "items": .array([])]])]
            default:
                return nil
            }
        }
        let saved = CodexLiveClient(transport: ProjectScript(script), workspace: "/studio",
                                    accountFingerprint: fingerprint, projectID: "r1")
        #expect(try await saved.openSavedChat("older").chat.id == "older")
        await #expect(throws: CodexLiveError.wrongWorkspace) { try await saved.latestReply(in: "another-project") }
        await saved.close()
        let live = CodexLiveClient(transport: ProjectScript(script), workspace: "/studio",
                                   accountFingerprint: fingerprint, projectID: "r1")
        #expect(try await live.attach().threadID == "older")
        await live.close()
    }

    @Test func refusesToListChatsWithoutReadingTheRegisteredProject() async throws {
        let fingerprint = try await pairedFingerprint()
        let transport = ProjectScript { method, _ in
            if method == "account/read" { return Self.account }
            #expect(method == "project/read")
            throw ProjectScript.Refusal(code: -32602, message: "Project is unavailable.")
        }
        let client = CodexLiveClient(transport: transport, workspace: "/stale-root",
                                     accountFingerprint: fingerprint, projectID: "r1")
        await #expect(throws: CodexLiveError.rejected("Project is unavailable.")) { try await client.listSavedChats() }
        await client.close()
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

    private static func thread(_ id: String, project: JSON?, cwd: String, updatedAt: Int = 1,
                               active: Bool = false) -> JSON {
        var thread: [String: JSON] = ["id": .string(id), "name": .string(id), "cwd": .string(cwd),
                                      "updatedAt": .integer(updatedAt),
                                      "status": ["type": .string(active ? "active" : "idle")]]
        thread["projectId"] = project
        return .object(thread)
    }
}

private struct ProjectScript: JSONMessageTransport {
    struct Refusal: Error {
        let code: Int
        let message: String
    }

    let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let notifyBefore: [String: String]
    private let projectChangeBeforeCursor: String?
    private let script: @Sendable (String, JSON) throws -> JSON?

    init(notifyBefore: [String: String] = [:], projectChangeBeforeCursor: String? = nil,
         _ script: @escaping @Sendable (String, JSON) throws -> JSON?) {
        (incoming, output) = AsyncThrowingStream.makeStream()
        self.notifyBefore = notifyBefore
        self.projectChangeBeforeCursor = projectChangeBeforeCursor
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
        if let reason = notifyBefore[method] {
            let notification: JSON = ["method": "account/updated",
                                      "params": ["authMode": "chatgpt", "planType": "plus", "reason": .string(reason)]]
            output.yield(try JSONEncoder().encode(notification))
        }
        if method == "project/list", let projectChangeBeforeCursor,
           request["params"]?["cursor"]?.string == projectChangeBeforeCursor {
            let notification: JSON = ["method": "project/changed",
                                      "params": ["projectId": "before", "changeType": "updated"]]
            output.yield(try JSONEncoder().encode(notification))
        }
        output.yield(try JSONEncoder().encode(response))
    }

    func close() async { output.finish() }
}

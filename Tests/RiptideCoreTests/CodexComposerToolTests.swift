import Testing
@testable import RiptideCore

struct CodexComposerToolTests {
    private static let cwd = "/project/worktree"
    private static let skillPath = "/project/worktree/.agents/skills/release-check/SKILL.md"
    private static let nativeSkill: JSON = ["type": "skill", "name": "release-check", "path": .string(skillPath)]
    private static let nativePlugin: JSON = ["type": "mention", "name": "Issue Board", "path": "plugin://issue-board@team"]

    @Test func discoversToolsForTheResumedWorkingDirectoryAndSendsNativeInputs() async throws {
        let client = Self.client { method, params, id in
            switch method {
            case "skills/list":
                #expect(params["cwds"] == .array([.string(Self.cwd)]))
                let enabled: JSON = ["name": "release-check", "path": .string(Self.skillPath),
                                     "enabled": .boolean(true), "interface": ["displayName": "Release Check"]]
                let disabled: JSON = ["name": "disabled", "path": "/tmp/disabled/SKILL.md", "enabled": .boolean(false)]
                return .reply(id, result: ["data": .array([
                    ["cwd": "/unrelated", "skills": .array([["name": "other", "path": "/tmp/other", "enabled": .boolean(true)]])],
                    ["cwd": .string(Self.cwd), "skills": .array([enabled, disabled, enabled])]
                ])])
            case "plugin/installed":
                #expect(params["cwds"] == .array([.string(Self.cwd)]))
                let installed: JSON = ["id": "issue-board@team", "name": "issue-board", "installed": .boolean(true),
                                       "enabled": .boolean(true), "availability": "AVAILABLE",
                                       "interface": ["displayName": "Issue Board"]]
                let blocked: JSON = ["id": "blocked@team", "name": "blocked", "installed": .boolean(true),
                                     "enabled": .boolean(true), "availability": "DISABLED_BY_ADMIN"]
                let uninstalled: JSON = ["id": "new@team", "name": "new", "installed": .boolean(false),
                                         "enabled": .boolean(true)]
                let disabled: JSON = ["id": "disabled@team", "name": "disabled", "installed": .boolean(true),
                                       "enabled": .boolean(false)]
                return .reply(id, result: ["marketplaces": .array([
                    ["name": "team", "plugins": .array([installed, blocked, uninstalled, disabled])]
                ])])
            case "turn/start":
                #expect(params["input"] == .array([["type": "text", "text": "Review the notes."], Self.nativeSkill, Self.nativePlugin]))
                return .reply(id, result: ["turn": ["id": "active"]])
            case "turn/steer":
                #expect(params["expectedTurnId"] == "active")
                #expect(params["input"] == .array([Self.nativeSkill, Self.nativePlugin]))
                return .reply(id, result: ["turnId": "active"])
            default:
                Issue.record("Unexpected composer request \(method)")
                return .failure(id, code: -32601, message: "Method not found")
            }
        }
        _ = try await client.openSavedChat("existing")
        let catalog = try await client.savedChatComposerTools()
        let tools = try #require(catalog.skills) + (try #require(catalog.plugins))
        #expect(tools.map(\.title) == ["Release Check", "Issue Board"])
        #expect(try await client.sendToSavedChat("Review the notes.", tools: tools, startOnly: true) == .started(turnID: "active"))
        await #expect(throws: CodexLiveError.rejected("Codex is already working on this chat.")) {
            _ = try await client.sendToSavedChat("", tools: tools, startOnly: true)
        }
        #expect(try await client.sendToSavedChat("", tools: tools) == .steered(turnID: "active"))
        #expect(QueuedChatMessage(text: "", codexTools: tools).displayText == "$release-check\n@Issue Board")
        await client.close()
    }

    @Test func preservesSkillsWhenTheHostDoesNotSupportPluginDiscovery() async throws {
        let client = Self.client { method, _, id in
            if method == "skills/list" {
                return .reply(id, result: ["data": .array([["cwd": .string(Self.cwd), "skills": .array([])]])])
            }
            #expect(method == "plugin/installed")
            return .failure(id, code: -32601, message: "Method not found")
        }
        _ = try await client.openSavedChat("existing")
        let catalog = try await client.savedChatComposerTools()
        #expect(catalog.skills?.isEmpty == true)
        #expect(catalog.plugins == nil)
        await client.close()
    }

    @Test func displaysServerEchoedSelectionsInTheConversation() {
        let message = CodexChatMessage(["id": "sent", "type": "userMessage", "content": .array([
            Self.nativeSkill, Self.nativePlugin
        ])])
        #expect(message?.text == "$release-check\n@Issue Board")
    }

    private static func client(_ response: @escaping @Sendable (String, JSON, JSON) throws -> JSON) -> CodexLiveClient {
        let transport = ScriptedTransport { message in
            let method = try #require(message["method"]?.string)
            if method == "initialized" { return [] }
            let id = try #require(message["id"])
            switch method {
            case "initialize":
                return [.reply(id, result: [:])]
            case "thread/read", "thread/resume":
                return [.reply(id, result: ["thread": ["id": "existing", "cwd": .string(cwd), "projectId": "project"]])]
            case "thread/turns/list":
                return [.reply(id, result: ["data": .array([])])]
            default:
                return [try response(method, try #require(message["params"]), id)]
            }
        }
        return CodexLiveClient(transport: transport, workspace: "/project", projectID: "project")
    }
}

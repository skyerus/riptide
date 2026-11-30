import Testing
@testable import RiptideCore

struct CodexPromptEditTests {
    @Test(arguments: [false, true])
    func createsOnlyAVerifiedForkBeforeThePrompt(firstTurn: Bool) async throws {
        let retained = firstTurn ? [] : [Self.turn(id: "retained")]
        let client = Self.client(sourceTurns: [Self.turn()] + retained, forkTurns: retained)
        let result = try await client.forkToEditSavedPrompt(in: "source", turnID: "latest", messageID: "prompt",
                                                           originalText: "Original prompt")
        #expect(result.id == "fork")
        await client.close()
    }

    @Test func rejectsAnUnexpectedForkTail() async {
        let client = Self.client(sourceTurns: [Self.turn()], forkTurns: [Self.turn()])
        await #expect(throws: CodexLiveError.promptEditForkUnconfirmed) {
            _ = try await client.forkToEditSavedPrompt(in: "source", turnID: "latest", messageID: "prompt",
                                                       originalText: "Original prompt")
        }
        await client.close()
    }

    @Test func rejectsLiveOrChangedHistoryBeforeCreatingAnything() async {
        let statusMessage = "Wait for this chat to finish working before editing its latest prompt."
        let staleMessage = "The chat has changed. Open its latest prompt to try again."
        let active = Self.client(sourceTurns: [], forkTurns: nil, status: "active")
        let changed = Self.client(sourceTurns: [Self.turn(id: "newer"), Self.turn()], forkTurns: nil)
        await #expect(throws: CodexLiveError.rejected(statusMessage)) {
            _ = try await active.forkToEditSavedPrompt(in: "source", turnID: "latest", messageID: "prompt",
                                                       originalText: "Original prompt")
        }
        await #expect(throws: CodexLiveError.rejected(staleMessage)) {
            _ = try await changed.forkToEditSavedPrompt(in: "source", turnID: "latest", messageID: "prompt",
                                                        originalText: "Original prompt")
        }
        await active.close()
        await changed.close()
    }

    @Test(arguments: [
        ["type": "image", "url": "https://example.invalid/photo.png"] as JSON,
        ["type": "mention", "name": "build", "path": "app://build"] as JSON,
        ["type": "text", "text": "extra user input"] as JSON
    ])
    func rejectsStructuredPromptsBeforeCreatingAnything(extraInput: JSON) async {
        let turn = Self.turn(content: [["type": "text", "text": "Original prompt"], extraInput])
        let client = Self.client(sourceTurns: [turn], forkTurns: nil)
        await #expect(throws: CodexLiveError.rejected("This turn can’t be edited as a single text prompt.")) {
            _ = try await client.forkToEditSavedPrompt(in: "source", turnID: "latest", messageID: "prompt",
                                                       originalText: "Original prompt")
        }
        await client.close()
    }

    private static func client(sourceTurns: [JSON], forkTurns: [JSON]?, status: String = "idle") -> CodexLiveClient {
        let transport = ScriptedTransport { message in
            let method = try #require(message["method"]?.string)
            if method == "initialized" { return [] }
            let id = try #require(message["id"])
            let params = try #require(message["params"])
            let result: JSON
            switch method {
            case "initialize":
                #expect(params["capabilities"]?["experimentalApi"] == .boolean(true))
                result = [:]
            case "account/read":
                result = ["account": ["type": "chatgpt"]]
            case "thread/read":
                #expect(params["threadId"] == "source")
                result = ["thread": ["id": "source", "cwd": "/fixture", "historyMode": "paginated",
                                     "status": ["type": .string(status)]]]
            case "thread/turns/list":
                #expect(params["itemsView"] == "full")
                #expect(params["sortDirection"] == "desc")
                if params["threadId"] == "source" {
                    #expect(params["limit"] == .integer(2))
                    result = ["data": .array(sourceTurns)]
                } else {
                    #expect(params["threadId"] == "fork")
                    #expect(params["limit"] == .integer(1))
                    result = ["data": .array(try #require(forkTurns))]
                }
            case "thread/fork":
                _ = try #require(forkTurns)
                #expect(params["threadId"] == "source")
                #expect(params["beforeTurnId"] == "latest")
                #expect(params["excludeTurns"] == .boolean(true))
                #expect(params["ephemeral"] == .boolean(false))
                #expect(params["deferGoalContinuation"] == .boolean(true))
                result = ["thread": ["id": "fork", "cwd": "/fixture", "historyMode": "paginated",
                                     "status": ["type": "idle"], "forkedFromId": "source"]]
            default:
                Issue.record("Unexpected method \(method)")
                return [.failure(id, code: -32601, message: "Unexpected method")]
            }
            return [.reply(id, result: result)]
        }
        return CodexLiveClient(transport: transport, workspace: "/fixture")
    }

    private static func turn(id: String = "latest", content: [JSON] = [["type": "text", "text": "Original prompt"]]) -> JSON {
        ["id": .string(id), "status": "completed", "items": .array([
            ["id": "prompt", "type": "userMessage", "content": .array(content)]
        ])]
    }
}

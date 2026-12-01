import Foundation
import Testing
@testable import RiptideCore

struct CodexChatOpeningTests {
    private static let thread: JSON = ["id": "selected", "cwd": "/project"]
    private static let recent: JSON = ["id": "latest", "status": "inProgress", "items": .array([
        ["type": "agentMessage", "id": "reply", "text": "The saved reply."]
    ])]

    @Test func compactOpeningEnablesSendingWithoutFetchingCompletedToolHistory() async throws {
        let transport = ScriptedTransport { request in
            if request["method"] == "initialized" { return [] }
            let id = try #require(request["id"])
            let params = request["params"]
            switch request["method"]?.string {
            case "initialize": return [.reply(id, result: [:])]
            case "thread/read": return [.reply(id, result: ["thread": Self.thread])]
            case "thread/resume":
                #expect(params?["initialTurnsPage"]?["itemsView"] == "summary")
                return [.reply(id, result: ["thread": Self.thread, "initialTurnsPage": [
                    "data": .array([["id": "earlier", "status": "completed", "items": .array([
                        ["type": "agentMessage", "id": "reply", "text": "Recent reply."]
                    ])]])
                ]])]
            case "turn/start": return [.reply(id, result: ["turn": ["id": "new-turn"]])]
            default:
                Issue.record("Unexpected request before the chat opened: \(request["method"]?.string ?? "none")")
                return []
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/project")
        let snapshot = try await client.openSavedChat("selected", preferCompactHistory: true)
        #expect(snapshot.hasDeferredHistoryDetails)
        #expect(snapshot.messages.map(\.text) == ["Recent reply."])
        #expect(try await client.sendToSavedChat("Follow up") == .started(turnID: "new-turn"))
        await client.close()
    }

    @Test func compactOpeningKeepsTheExistingLiveWorkflowGuard() async throws {
        let activeThread: JSON = ["id": "selected", "cwd": "/project", "status": ["type": "active"]]
        let transport = ScriptedTransport { request in
            if request["method"] == "initialized" { return [] }
            let id = try #require(request["id"])
            let params = request["params"]
            switch request["method"]?.string {
            case "initialize": return [.reply(id, result: [:])]
            case "thread/read": return [.reply(id, result: ["thread": activeThread])]
            case "thread/resume":
                #expect(params?["initialTurnsPage"]?["itemsView"] == "full")
                #expect(params?["initialTurnsPage"]?["limit"] == .integer(1))
                return [.reply(id, result: ["thread": activeThread, "initialTurnsPage": [
                    "data": .array([["id": "latest", "status": "inProgress", "items": .array([
                        ["id": "review", "type": "enteredReviewMode", "review": "Current changes"]
                    ])]])
                ]])]
            default:
                Issue.record("Unexpected request during the active review: \(request["method"]?.string ?? "none")")
                return []
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/project")
        let snapshot = try await client.openSavedChat("selected", preferCompactHistory: true)
        #expect(!snapshot.hasDeferredHistoryDetails)
        #expect(snapshot.activeTurnID == "latest")
        #expect(snapshot.turns.first?.isReviewing == true)
        await #expect(throws: CodexLiveError.rejected("Codex is already working on this chat.")) {
            try await client.sendToSavedChat("Hold this until the review completes.")
        }
        await client.close()
    }

    @Test func compactOpeningQueuesSteersWhenATurnStartsDuringAttachment() async throws {
        let transport = ScriptedTransport { request in
            if request["method"] == "initialized" { return [] }
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize": return [.reply(id, result: [:])]
            case "thread/read": return [.reply(id, result: ["thread": Self.thread])]
            case "thread/resume":
                #expect(request["params"]?["initialTurnsPage"]?["itemsView"] == "summary")
                return [.reply(id, result: ["thread": Self.thread,
                                            "initialTurnsPage": ["data": .array([Self.recent])]])]
            default:
                Issue.record("The compact snapshot should not fetch a second, overlapping active transcript.")
                return []
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/project")
        let snapshot = try await client.openSavedChat("selected", preferCompactHistory: true)
        #expect(snapshot.activeTurnID == "latest")
        #expect(snapshot.compactActiveTurnID == "latest")
        await #expect(throws: CodexLiveError.rejected("Codex is already working on this chat.")) {
            try await client.sendToSavedChat("Queue until live state is known.")
        }
        await client.close()
    }

    @Test func historyDetailsReadOnlyTheOpeningTurnIDsAcrossPages() async throws {
        let transport = ScriptedTransport { request in
            if request["method"] == "initialized" { return [] }
            let id = try #require(request["id"])
            let params = request["params"]
            switch request["method"]?.string {
            case "initialize": return [.reply(id, result: [:])]
            case "thread/read":
                #expect(params?["includeTurns"] == .boolean(false))
                return [.reply(id, result: ["thread": Self.thread])]
            case "thread/turns/list":
                #expect(params?["itemsView"] == "full")
                #expect(params?["limit"] == .integer(3))
                if params?["cursor"] == nil {
                    return [.reply(id, result: ["data": .array([
                        ["id": "new-after-open", "status": "inProgress"],
                        ["id": "recent-completed", "status": "completed"]
                    ]), "nextCursor": "previous-page"])]
                }
                #expect(params?["cursor"] == "previous-page")
                return [.reply(id, result: ["data": .array([["id": "earlier", "status": "completed"]])])]
            default:
                Issue.record("The detail connection must not resume or write to the chat.")
                return []
            }
        }
        let details = CodexLiveClient(transport: transport, workspace: "/project")
        #expect(try await details.readSavedChatOpeningDetails("selected", turnIDs: ["recent-completed", "earlier"],
                                                             readOnly: false).map(\.id) == ["earlier", "recent-completed"])
    }

    @Test func historyAppearsBeforeTheWriterRespondsAndRemainsReadableWhenLocked() async throws {
        let (shown, show) = AsyncStream<[String]>.makeStream()
        let transport = OpeningTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                return .reply(id, result: [:])
            case "thread/read":
                #expect(request["params"]?["includeTurns"] == .boolean(false))
                return .reply(id, result: ["thread": Self.thread])
            case "thread/list":
                #expect(request["params"]?["includedThreadIds"] == .array(["selected"]))
                return .reply(id, result: ["data": .array([Self.thread])])
            case "thread/resume":
                var iterator = shown.makeAsyncIterator()
                #expect(await iterator.next() == ["The saved reply."])
                return .failure(id, code: -32600, message: "thread selected already has an active writer")
            case "thread/turns/list":
                if request["params"]?["cursor"] == "older" {
                    return .reply(id, result: ["data": .array([["id": "earlier", "status": "completed"]])])
                }
                #expect(request["params"]?["limit"] == .integer(12))
                return .reply(id, result: ["data": .array([Self.recent]), "nextCursor": "older"])
            default:
                Issue.record("Unexpected request: \(request)")
                return .failure(id, code: -32601, message: "Method not found")
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/project")
        let snapshot = try await client.openSavedChat("selected") { turns in
            show.yield(turns.flatMap(\.messages).map(\.text))
        }
        #expect(snapshot.isReadOnly)
        #expect(snapshot.messages.map(\.text) == ["The saved reply."])
        #expect(snapshot.activeTurnID == nil)
        #expect(snapshot.hasOlderTurns)
        let older = try await client.loadOlderSavedChatTurns()
        #expect(older.turns.map(\.id) == ["earlier"])
        #expect(!older.hasOlderTurns)
        await #expect(throws: CodexLiveError.connectionClosed) { try await client.sendToSavedChat("New message") }
        await client.close()
    }

    @Test func readOnlyPaginationRechecksProjectAfterReadingEachPage() async throws {
        let project = ChatProject()
        let transport = OpeningTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize": return .reply(id, result: [:])
            case "thread/read":
                return .reply(id, result: ["thread": ["id": "selected", "projectId": await project.id]])
            case "thread/resume":
                return .failure(id, code: -32600, message: "thread selected already has an active writer")
            case "thread/turns/list":
                if request["params"]?["cursor"] == "older" {
                    await project.move()
                    return .reply(id, result: ["data": .array([["id": "earlier", "status": "completed"]])])
                }
                return .reply(id, result: ["data": .array([Self.recent]), "nextCursor": "older"])
            default:
                Issue.record("Unexpected request: \(request)")
                return .failure(id, code: -32601, message: "Method not found")
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: nil, projectID: "first-project")
        #expect(try await client.openSavedChat("selected").isReadOnly)
        await #expect(throws: CodexLiveError.wrongWorkspace) { try await client.loadOlderSavedChatTurns() }
        await client.close()
    }

    @Test func writerFallbackNeverReadsHistoryFromAnotherWorkspace() async throws {
        let transport = ScriptedTransport { request in
            if request["method"] == "initialized" { return [] }
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize": return [.reply(id, result: [:])]
            case "thread/read": return [.reply(id, result: ["thread": Self.thread])]
            default:
                Issue.record("An out-of-scope chat must never be resumed or read.")
                return []
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/other-project")
        await #expect(throws: CodexLiveError.wrongWorkspace) { try await client.openSavedChat("selected") }
        await client.close()
    }

    @Test func olderBackendsCanResumeWithoutTheOptionalHistoryPage() async throws {
        let transport = ScriptedTransport { request in
            if request["method"] == "initialized" { return [] }
            let id = try #require(request["id"])
            let params = request["params"]
            switch request["method"]?.string {
            case "initialize": return [.reply(id, result: [:])]
            case "thread/read":
                let thread: JSON = params?["includeTurns"] == .boolean(true)
                    ? ["id": "selected", "cwd": "/project", "turns": .array([Self.recent])] : Self.thread
                return [.reply(id, result: ["thread": thread])]
            case "thread/resume":
                if params?["initialTurnsPage"] != nil {
                    return [.failure(id, code: -32601, message: "list_turns is not supported yet")]
                }
                return [.reply(id, result: ["thread": Self.thread])]
            case "thread/turns/list": return [.failure(id, code: -32601, message: "list_turns is not supported yet")]
            default:
                Issue.record("Unexpected request: \(request)")
                return []
            }
        }
        let client = CodexLiveClient(transport: transport, workspace: "/project")
        let snapshot = try await client.openSavedChat("selected")
        #expect(!snapshot.isReadOnly)
        #expect(snapshot.messages.map(\.text) == ["The saved reply."])
        #expect(snapshot.activeTurnID == "latest")
        await client.close()
    }
}

private actor ChatProject {
    private(set) var id: JSON = "first-project"
    func move() { id = "second-project" }
}

private struct OpeningTransport: JSONMessageTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let handler: @Sendable (JSON) async throws -> JSON

    init(handler: @escaping @Sendable (JSON) async throws -> JSON) {
        (incoming, output) = AsyncThrowingStream.makeStream()
        self.handler = handler
    }

    func send(_ data: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: data)
        guard request["id"] != nil else { return }
        let response = try await handler(request)
        output.yield(try JSONEncoder().encode(response))
    }
}

import Testing
@testable import RiptideCore

struct CodexChatManagementTests {
    private static let cwd = "/disposable"
    private static let pinnedID = "01984de2-8f74-7c91-a3b2-5c5e937cf318"

    @Test func searchesArchivedTranscriptTextAcrossPagesWithinThePairedWorkspace() async throws {
        let client = Self.client { method, params, id in
            #expect(method == "thread/search")
            #expect(params["searchTerm"] == "mangrove")
            #expect(params["cwd"] == nil)
            #expect(params["currentAccountOnly"] == .boolean(true))
            #expect(params["archived"] == .boolean(true))
            let local: JSON = ["thread": Self.thread("match", name: "Release planning"), "snippet": "mangrove budget"]
            if params["cursor"] == "next" {
                return .reply(id, result: ["data": .array([local]), "nextCursor": .null])
            }
            let elsewhere: JSON = ["thread": Self.thread("elsewhere", cwd: "/elsewhere"), "snippet": "mangrove"]
            return .reply(id, result: ["data": .array([elsewhere, local]), "nextCursor": "next"])
        }
        let result = try await client.searchSavedChats(" mangrove ", archived: true)
        #expect(result.map(\.id) == ["match"])
        #expect(result.first?.snippet == "mangrove budget")
        #expect(result.first?.chat.title == "Release planning")
        await client.close()
    }

    @Test func fallsBackToTitleSearchAndHidesPinningOnOlderServers() async throws {
        let client = Self.client { method, params, id in
            switch method {
            case "thread/search", "threadSection/list":
                return .failure(id, code: -32601, message: "Method not found")
            case "thread/list":
                #expect(params["searchTerm"] == "plan")
                #expect(params["archived"] == .boolean(false))
                return .reply(id, result: ["data": .array([
                    Self.thread("matches", name: "Planning"), Self.thread("ignored-filter", name: "Elsewhere")
                ])])
            default:
                Issue.record("Unexpected method \(method)")
                return .failure(id, code: -32601, message: "Unexpected method")
            }
        }
        let result = try await client.searchSavedChats("plan")
        #expect(result.map(\.id) == ["matches"])
        #expect(result.first?.snippet == nil)
        #expect(try await client.listPinnedChats() == nil)
        await client.close()
    }

    @Test func sendsNativeRenameForkArchiveRestoreAndPinRequests() async throws {
        let client = Self.client { method, params, id in
            let source = Self.thread("source")
            switch method {
            case "thread/read":
                #expect(params["threadId"] == "source")
                #expect(params["includeTurns"] == .boolean(false))
                return .reply(id, result: ["thread": source])
            case "thread/name/set":
                #expect(params["threadId"] == "source")
                #expect(params["name"] == "Release plan")
            case "thread/fork":
                #expect(params["threadId"] == "source")
                #expect(params["ephemeral"] == .boolean(false))
                #expect(params["excludeTurns"] == .boolean(true))
                #expect(params["deferGoalContinuation"] == .boolean(true))
                return .reply(id, result: ["thread": Self.thread("fork", name: "Forked plan")])
            case "thread/archive":
                #expect(params["threadId"] == "source")
            case "thread/unarchive":
                #expect(params["threadId"] == "source")
                return .reply(id, result: ["thread": source])
            case "threadSection/list":
                return .reply(id, result: ["data": .array([["id": .string(Self.pinnedID), "name": "Pinned"]])])
            case "thread/list":
                #expect(params["sectionId"] == .string(Self.pinnedID))
                #expect(params["sortKey"] == "section_position")
                return .reply(id, result: ["data": .array([source])])
            case "thread/section/move":
                #expect(params["threadId"] == "source")
                #expect(params["sectionId"] == .string(Self.pinnedID) || params["sectionId"] == .null)
            default:
                Issue.record("Unexpected method \(method)")
            }
            return .reply(id, result: [:])
        }
        #expect(try await client.renameSavedChat("source", name: " Release plan ").title == "Release plan")
        #expect(try await client.forkSavedChat("source").id == "fork")
        #expect(try await client.archiveSavedChat("source").id == "source")
        #expect(try await client.restoreSavedChat("source").id == "source")
        #expect(try await client.listPinnedChats()?.map(\.id) == ["source"])
        try await client.setSavedChatPinned("source", pinned: true)
        try await client.setSavedChatPinned("source", pinned: false)
        await client.close()
    }

    @Test func refusesToMutateChatsOutsideThePairingOrArchiveAnActiveTurn() async throws {
        let client = Self.client { method, params, id in
            #expect(method == "thread/read")
            let chatID = try #require(params["threadId"]?.string)
            let thread = chatID == "outside" ? Self.thread(chatID, cwd: "/outside") : Self.thread(chatID, status: "active")
            return .reply(id, result: ["thread": thread])
        }
        await #expect(throws: CodexLiveError.wrongWorkspace) {
            _ = try await client.renameSavedChat("outside", name: "Do not change")
        }
        await #expect(throws: CodexLiveError.rejected("Wait for this chat to finish working before archiving it.")) {
            _ = try await client.archiveSavedChat("working")
        }
        await client.close()
    }

    @Test func archivedTranscriptUsesReadOnlyHistoryWithoutResuming() async throws {
        let client = Self.client { method, params, id in
            #expect(params["threadId"] == "archived")
            switch method {
            case "thread/read": return .reply(id, result: ["thread": Self.thread("archived")])
            case "thread/turns/list":
                #expect(params["limit"] == .integer(30))
                let cursor = params["cursor"]?.string
                #expect(cursor == nil || cursor == "earlier")
                let item: JSON = ["id": "reply", "type": "agentMessage", "phase": "final_answer",
                                  "text": cursor == nil ? "Archived answer" : "Earlier archived answer"]
                return .reply(id, result: [
                    "nextCursor": cursor == nil ? "earlier" : .null,
                    "data": .array([["id": "turn", "status": "completed", "items": .array([item])]])
                ])
            default:
                Issue.record("Read-only transcript issued \(method)")
                return .failure(id, code: -32601, message: "Unexpected method")
            }
        }
        let archive = try await client.readArchivedChat("archived")
        #expect(archive.messages.map(\.text) == ["Archived answer"])
        #expect(archive.activeTurnID == nil)
        let earlier = try await client.readArchivedChat("archived", before: try #require(archive.olderTurnsCursor))
        #expect(earlier.messages.map(\.text) == ["Earlier archived answer"])
        #expect(!earlier.hasOlderTurns)
        await client.close()
    }

    @Test func linkedChatsAreScopedToAnAdvertisedPaginatedParent() async throws {
        let client = Self.client { method, params, id in
            let linked: JSON = ["id": "linked", "cwd": .string(Self.cwd), "name": "Linked chat",
                                "attachedToThreadId": "source", "historyMode": "paginated"]
            switch method {
            case "thread/read":
                let thread: JSON = params["threadId"] == "source"
                    ? ["id": "source", "cwd": .string(Self.cwd), "attachedToThreadId": .null, "historyMode": "paginated"]
                    : Self.thread("older")
                return .reply(id, result: ["thread": thread])
            case "thread/list":
                #expect(params["attachedToThreadId"] == "source")
                return .reply(id, result: ["data": .array([Self.thread("ordinary"), linked])])
            case "thread/fork":
                #expect(params["threadId"] == "source")
                #expect(params["attachToSource"] == .boolean(true))
                #expect(params["deferGoalContinuation"] == nil)
                return .reply(id, result: ["thread": linked])
            default:
                Issue.record("Unexpected method \(method)")
                return .failure(id, code: -32601, message: "Unexpected method")
            }
        }
        #expect(try await client.createAttachedChat(to: "source").attachedToThreadID == "source")
        #expect(try await client.listAttachedChats(to: "source").map(\.id) == ["linked"])
        await #expect(throws: CodexLiveError.methodUnavailable("Linked chats require a Codex chat with paginated history on a supported server.")) {
            _ = try await client.createAttachedChat(to: "older")
        }
        await client.close()
    }

    private static func client(_ response: @escaping @Sendable (String, JSON, JSON) throws -> JSON) -> CodexLiveClient {
        let transport = ScriptedTransport { message in
            let method = try #require(message["method"]?.string)
            if method == "initialized" { return [] }
            let id = try #require(message["id"])
            let params = try #require(message["params"])
            switch method {
            case "initialize":
                #expect(params["capabilities"]?["experimentalApi"] == .boolean(true))
                return [.reply(id, result: [:])]
            case "account/read":
                return [.reply(id, result: ["account": ["type": "chatgpt"]])]
            default:
                return [try response(method, params, id)]
            }
        }
        return CodexLiveClient(transport: transport, workspace: cwd)
    }

    private static func thread(_ id: String, cwd: String = "/disposable", name: String = "Saved chat", status: String = "idle") -> JSON {
        ["id": .string(id), "cwd": .string(cwd), "name": .string(name), "status": ["type": .string(status)]]
    }
}

import Foundation
import Testing
@testable import RiptideCore

struct ACPCapabilityTests {
    @Test(arguments: [false, true])
    func fastHistoryReopensThroughAnOlderSSHWrapper(advertisesFastResume: Bool) async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                var capabilities: [String: JSON] = ["loadSession": .boolean(true)]
                if advertisesFastResume { capabilities["_meta"] = ["app.riptide.fastResume": .integer(1)] }
                return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": .object(capabilities)])]
            case "_riptide/session/resume":
                #expect(advertisesFastResume)
                return [.failure(id, code: -32602, message: "Older SSH pairing")]
            case "session/load":
                return [
                    .notification("session/update", params: ["sessionId": "saved", "update": [
                        "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Full history"]
                    ]]),
                    .reply(id, result: [:])
                ]
            default:
                Issue.record("Unexpected ACP request \(request)")
                return []
            }
        }
        let client = ACPClient(transport: transport, restrictedSSH: true)
        let opened = try await client.load(sessionID: "saved", cwd: "/disposable", cachedHistory: nil, fastResume: true)
        #expect(opened.events == [.message(sessionID: "saved", messageID: nil, role: .assistant, text: "Full history")])
        #expect(opened.historySnapshot == nil)
        await client.close()
    }

    @Test(arguments: [false, true])
    func restrictedSSHCanInitializeWithAnOlderWrapper(supportsProgress: Bool) async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            #expect(request["method"] == "initialize")
            let capabilities = request["params"]?["clientCapabilities"]
            if id == .integer(1) || id == .integer(2) {
                #expect(capabilities?["_meta"]?["app.riptide.assistantProgress"] == .boolean(true))
                #expect(capabilities?["_meta"]?["app.riptide.fastResume"] == .boolean(true))
                #expect(capabilities?["session"] == (id == .integer(1) ? ["configOptions": ["boolean": [:]]] : nil))
                return [.failure(id, code: -32602, message: "Unsupported capability")]
            }
            if id == .integer(3) {
                #expect(capabilities == ["_meta": ["app.riptide.assistantProgress": .boolean(true)]])
                if !supportsProgress { return [.failure(id, code: -32602, message: "Use empty capabilities")] }
            } else {
                #expect(!supportsProgress)
                #expect(id == .integer(4))
                #expect(capabilities == [:])
            }
            return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                "loadSession": .boolean(true),
            ]])]
        }
        let client = ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: true)
        #expect(try await client.canLoadSessions())
        await client.close()
    }

    @Test func generatedImageIsRestoredAndDownloadedThroughACP() async throws {
        let id = try #require(UUID(uuidString: "1a43efcf-369c-4a75-8613-f726903c6fd9"))
        let first = Data(repeating: 42, count: 512 * 1024)
        let last = Data([1, 2, 3])
        let transport = ScriptedTransport { request in
            let requestID = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                #expect(request["params"]?["clientCapabilities"]?["_meta"]?["app.riptide.generatedImage"] == .boolean(true))
                return [.reply(requestID, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                    "loadSession": .boolean(true)
                ]])]
            case "session/load":
                return [
                    .notification("session/update", params: ["sessionId": "saved", "update": [
                        "sessionUpdate": "agent_message_chunk",
                        "_meta": ["app.riptide.generatedImage": .string(id.uuidString.lowercased())],
                        "content": ["type": "text", "text": "Image generated on the agent host."]
                    ]]),
                    .notification("session/update", params: ["sessionId": "saved", "update": [
                        "sessionUpdate": "agent_message_chunk",
                        "content": ["type": "text", "text": "Here is the diagram."]
                    ]]),
                    .reply(requestID, result: [:])
                ]
            case "_riptide/image/read":
                #expect(request["params"]?["sessionId"] == "saved")
                #expect(request["params"]?["imageId"] == .string(id.uuidString.lowercased()))
                let offset = request["params"]?["offset"]?.integer
                #expect(offset == 0 || offset == first.count)
                return [.reply(requestID, result: [
                    "data": .string((offset == 0 ? first : last).base64EncodedString()),
                    "done": .boolean(offset != 0)
                ])]
            default:
                Issue.record("Unexpected ACP request \(request)")
                return []
            }
        }
        let client = ACPClient(transport: transport, restrictedSSH: true)
        let opened = try await client.load(sessionID: "saved", cwd: "/disposable")
        var transcript = Transcript()
        for event in opened.events { transcript.apply(event) }
        #expect(transcript.entries.map(\.content) == [
            .message(.assistant, ""), .message(.assistant, "Here is the diagram.")
        ])
        #expect(transcript.entries.first?.photos == [.init(name: "Generated image", source: .agentImage(id))])
        #expect(try await client.readGeneratedImage(id, sessionID: "saved") == first + last)
        await client.close()
    }

    @Test func acpStagesBinaryFilesAndSendsImageContentBlocks() async throws {
        let photo = ChatAttachment(name: "Photo.jpg", data: Data([1, 2, 3]), imageMIMEType: "image/jpeg")
        let document = ChatAttachment(name: "Report.pdf", data: Data([37, 80, 68, 70]))
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            let params = request["params"]
            switch request["method"]?.string {
            case "initialize":
                return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                    "promptCapabilities": ["image": .boolean(true)],
                    "_meta": ["riptide.app/attachments": .integer(1)],
                ]])]
            case "riptide/stageAttachments":
                #expect(params?["files"]?.array == [[
                    "name": "Report.pdf", "dataBase64": .string(document.data.base64EncodedString()),
                ]])
                return [.reply(id, result: ["paths": .array(["/tmp/private/1-Report.pdf"])])]
            case "session/prompt":
                #expect(params?["sessionId"] == "selected")
                #expect(params?["prompt"]?.array == [
                    ["type": "text", "text": "Review these"],
                    ["type": "text", "text": "Attached file: Report.pdf\nHost path: /tmp/private/1-Report.pdf"],
                    ["type": "text", "text": "Attached image: Photo.jpg"],
                    ["type": "image", "mimeType": "image/jpeg", "data": .string(photo.data.base64EncodedString())],
                ])
                return [.reply(id, result: ["stopReason": "end_turn"])]
            default:
                Issue.record("Unexpected ACP attachment RPC")
                return [.failure(id, code: -32601, message: "Unexpected request")]
            }
        }
        let client = ACPClient(transport: transport, restrictedSSH: true)
        #expect(try await client.prompt("Review these", sessionID: "selected", attachments: [photo, document]) == "end_turn")
        await client.close()
    }

    @Test func ACPReissuesApprovalOnlyOnTheCurrentConnection() async throws {
        func connection() -> ACPClient {
            let transport = ScriptedTransport { request in
                let id = try #require(request["id"])
                switch request["method"]?.string {
                case "initialize":
                    return [.reply(id, result: [
                        "protocolVersion": .integer(1), "agentCapabilities": ["loadSession": .boolean(true)]
                    ])]
                case "session/load":
                    #expect(request["params"]?["sessionId"] == "saved")
                    return [
                        .request("session/request_permission", id: "wire-approval", params: [
                            "sessionId": "saved", "toolCall": ["title": "Sample command"],
                            "options": .array([["optionId": "no", "name": "Deny", "kind": "reject_once"]])
                        ]),
                        .reply(id, result: [:])
                    ]
                default:
                    #expect(id == "wire-approval")
                    #expect(request["result"]?["outcome"]?["optionId"] == "no")
                    return []
                }
            }
            return ACPClient(transport: transport)
        }
        let first = connection()
        _ = try await first.load(sessionID: "saved", cwd: "/disposable")
        var firstEvents = first.events.makeAsyncIterator()
        let firstEvent = await firstEvents.next()
        guard case .permission(let previous) = firstEvent else {
            Issue.record("No approval was received while loading")
            return
        }
        await first.close()
        let next = connection()
        _ = try await next.load(sessionID: "saved", cwd: "/disposable")
        var nextEvents = next.events.makeAsyncIterator()
        let nextEvent = await nextEvents.next()
        guard case .permission(let current) = nextEvent else {
            Issue.record("No approval was reissued by the backend")
            return
        }
        #expect(previous.id != current.id)
        await #expect(throws: ACPError.permissionExpired) {
            try await next.resolve(previous.id, optionID: "no")
        }
        try await next.resolve(current.id, optionID: "no")
        await next.close()
    }

    @Test @MainActor func paginatedSessionsReopenWithTheirOwnWorkingDirectory() async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                #expect(request["params"]?["protocolVersion"] == .integer(1))
                return [.reply(id, result: [
                    "protocolVersion": .integer(1),
                    "agentCapabilities": ["loadSession": .boolean(true), "sessionCapabilities": ["list": [:]]]
                ])]
            case "session/list" where request["params"]?["cursor"] == nil:
                return [.reply(id, result: [
                    "sessions": .array([["sessionId": "main", "title": "Main", "cwd": "/main"]]),
                    "nextCursor": "next"
                ])]
            case "session/list":
                #expect(request["params"]?["cursor"] == "next")
                return [.reply(id, result: [
                    "sessions": .array([["sessionId": "other", "title": "Design notes", "cwd": "/another-workspace"]])
                ])]
            case "session/load":
                #expect(request["params"]?["sessionId"] == "other")
                #expect(request["params"]?["cwd"] == "/another-workspace")
                return [.notification("session/update", params: [
                    "sessionId": "other",
                    "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Saved reply"]]
                ]), .reply(id, result: [:])]
            default:
                Issue.record("Unexpected request.")
                return [.failure(id, code: -32601, message: "Unexpected request.")]
            }
        }
        let target = AgentTarget(id: "target", name: "Demo", mainSessionID: "main", cwd: "/main")
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        await model.refreshSessions()
        #expect(model.sessions.map(\.id) == ["main", "other"])
        await model.open("other")
        #expect(model.title == "Design notes")
        #expect(model.selected.transcript.entries.map(\.content) == [.message(.assistant, "Saved reply")])
        #expect(model.selected.configOptions.isEmpty)
        #expect(model.selected.context == nil)
    }

    @Test @MainActor func chatShowsTheReportedModelBeforeTheChoicesAreAvailable() async {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                return [.reply(id, result: ["protocolVersion": .integer(1),
                                           "agentCapabilities": ["loadSession": .boolean(true)]])]
            case "session/load":
                return [.reply(id, result: [
                    "models": ["currentModelId": "openai-codex:gpt-6.2-sol", "availableModels": .array([])],
                    "configOptions": .array([
                        ["id": "model", "type": "select", "name": "Model", "category": "model",
                         "currentValue": "", "options": .array([])]
                    ])
                ])]
            case "session/new":
                return [.reply(id, result: [
                    "sessionId": "new",
                    "configOptions": .array([
                        ["id": "model", "type": "select", "name": "Model", "category": "model",
                         "currentValue": "openai-codex:gpt-6.1-sol-900k",
                         "options": .array([["value": "atlas", "name": "Atlas"]])]
                    ])
                ])]
            default:
                Issue.record("Unexpected ACP call")
                return []
            }
        }
        let target = AgentTarget(id: "target", name: "Demo", mainSessionID: "main", cwd: "/main")
        let client = ACPClient(transport: transport)
        let model = AgentChatModel(target: target, client: client)

        await model.showMain()
        #expect(model.selected.modelName == "6.2 Sol")
        #expect(!model.selected.hasConfigChoices)

        #expect(await model.createChat())
        #expect(model.selected.modelName == "6.1 Sol · 900K")
        #expect(model.selected.hasConfigChoices)

        await model.showMain()
        #expect(model.selected.modelName == "6.2 Sol")
        await client.close()
    }

    @Test @MainActor func hermesDelegatesOnlyIntoTheOpenChatAndKeepsTheReplyInHistory() async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                return [.reply(id, result: ["protocolVersion": .integer(1),
                                           "agentCapabilities": ["loadSession": .boolean(true)]])]
            case "session/load":
                #expect(request["params"]?["sessionId"] == "existing")
                return [.reply(id, result: [:])]
            case "session/prompt":
                #expect(request["params"]?["sessionId"] == "existing")
                #expect(request["params"]?["prompt"]?.array?.first?["text"] == "Read the notes")
                return [("unrelated", "Do not speak this"), ("existing", "The notes "), ("existing", "are ready.")]
                    .map { session, body in
                        JSON.notification("session/update", params: ["sessionId": .string(session), "update": [
                            "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(body)]
                        ]])
                    } + [.reply(id, result: ["stopReason": "end_turn"])]
            default:
                Issue.record("Unexpected ACP call")
                return []
            }
        }
        let client = ACPClient(transport: transport)
        let model = AgentChatModel(target: AgentTarget(id: "target", name: "Hermes", mainSessionID: "existing", cwd: "/demo"),
                                   client: client)
        await model.showMain()
        await #expect(throws: ACPError.rejected("This chat is already working or no longer open.")) {
            try await model.submitHermesVoice("Wrong chat", in: "unrelated")
        }
        #expect(try await model.submitHermesVoice("Read the notes", in: "existing") == "The notes are ready.")
        let expected: [ChatEntry.Content] = [
            .message(.user, "Read the notes"), .message(.assistant, "The notes are ready.")
        ]
        let deadline = ContinuousClock.now + .seconds(2)
        while model.selected.transcript.entries.map(\.content) != expected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.selected.transcript.entries.map(\.content) == expected)
        #expect(model.selected.transcript.entries.first?.receipt == .seen)
        await client.close()
    }

    @Test(arguments: [false, true])
    @MainActor func openClawNewChatNeedsTheHostToEchoTheNewAgentScopedKey(hasOpenedMain: Bool) async throws {
        for reportsFreshKey in [true, false] {
            let transport = ScriptedTransport { request in
                let id = try #require(request["id"])
                switch request["method"]?.string {
                case "initialize":
                    return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                        "loadSession": .boolean(true), "sessionCapabilities": ["list": [:]]
                    ]])]
                case "session/load":
                    return [.reply(id, result: [:])]
                case "session/list":
                    return [.reply(id, result: ["sessions": .array([
                        ["sessionId": "current", "cwd": "/demo", "_meta": ["sessionKey": "agent:ops:main"]]
                    ])])]
                case "session/new":
                    let key = try #require(request["params"]?["_meta"]?["sessionKey"]?.string)
                    #expect(key.hasPrefix("agent:ops:riptide-"))
                    return [.notification("session/update", params: ["sessionId": "new", "update": [
                        "sessionUpdate": "session_info_update",
                        "_meta": ["sessionKey": reportsFreshKey ? .string(key) : "agent:ops:main"]
                    ]]), .reply(id, result: ["sessionId": "new"])]
                default:
                    Issue.record("Unexpected ACP call")
                    return []
                }
            }
            let client = ACPClient(transport: transport)
            let model = AgentChatModel(target: AgentTarget(id: "target", name: "OpenClaw", mainSessionID: "current", cwd: "/demo"),
                                       connect: { client })
            if hasOpenedMain { await model.showMain() }
            #expect(await model.createChat(openClaw: true) == reportsFreshKey)
            if reportsFreshKey {
                #expect(model.selectedID == "new")
                let key = try await model.openClawVoiceSessionKey(for: "new")
                #expect(key.hasPrefix("agent:ops:riptide-"))
            } else {
                #expect(model.selectedID == "current")
            }
            await client.close()
        }
    }

    @Test @MainActor func createsAndKeepsAnUnlistedNewChatWithoutOpeningMain() async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                    "loadSession": .boolean(true), "sessionCapabilities": ["list": [:]]
                ]])]
            case "session/list":
                return [.reply(id, result: ["sessions": .array([
                    ["sessionId": "saved", "cwd": "/paired", "title": "Host-created chat"],
                    ["sessionId": "other", "cwd": "/elsewhere", "title": "Other workspace"]
                ])])]
            case "session/new":
                #expect(request["params"]?["cwd"] == "/paired")
                return [.reply(id, result: ["sessionId": "new"])]
            default:
                Issue.record("Unexpected ACP call")
                return []
            }
        }
        let target = AgentTarget(id: "target", name: "Hermes", mainSessionID: "main", cwd: "/paired")
        let model = AgentChatModel(target: target, connect: { ACPClient(transport: transport) })
        #expect(await model.createChat())
        #expect(model.selectedID == "new")
        #expect(model.selected.loaded)
        await model.refreshSessions()
        #expect(model.sessions.map(\.id) == ["saved", "new"])
    }

    @Test @MainActor func unavailableMainDoesNotSilentlyCreateAnotherSession() async {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            guard request["method"] == "initialize" else {
                Issue.record("History is unsupported; no session RPC should be sent.")
                return [.failure(id, code: -32601, message: "Unexpected request.")]
            }
            return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [:]])]
        }
        let target = AgentTarget(id: "target", name: "Demo", mainSessionID: "main", cwd: "/main")
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        await model.showMain()
        #expect(model.selectedID == "main")
        #expect(!model.selected.loaded)
        #expect(model.selected.error == ACPError.historyUnavailable.errorDescription)
    }

    @Test func ACPPairingValidatesPinnedSessionWithoutAnOptionalCatalog() async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                #expect(request["params"]?["clientCapabilities"] == ["session": ["configOptions": ["boolean": [:]]]])
                return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                    "loadSession": .boolean(true)
                ]])]
            case "session/list":
                Issue.record("ACP v1 hosts that omit list must never receive session/list.")
                return [.failure(id, code: -32601, message: "Not advertised")]
            case "session/load":
                #expect(request["params"]?["sessionId"] == "pinned-main")
                #expect(request["params"]?["cwd"] == "/paired-workspace")
                return [.notification("session/update", params: ["sessionId": "pinned-main", "update": [
                    "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Replayed"]
                ]]), .reply(id, result: [:])]
            default:
                Issue.record("Unexpected ACP request \(request)")
                return []
            }
        }
        let client = ACPClient(transport: transport, usesLegacyRiptideExtensions: false)
        try await client.validatePairing(sessionID: "pinned-main", cwd: "/paired-workspace")
        await client.close()
    }

    @Test func ACPPairingRejectsListedWorkspaceMismatchBeforeOpeningFallback() async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                    "loadSession": .boolean(true), "sessionCapabilities": ["list": [:]]
                ]])]
            case "session/list":
                return [.reply(id, result: ["sessions": .array([
                    ["sessionId": "pinned-main", "cwd": "/other-workspace"]
                ])])]
            case "session/load", "session/new":
                Issue.record("A catalog mismatch must not open or create a replacement chat.")
                return [.failure(id, code: -32601, message: "Unexpected")]
            default:
                Issue.record("Unexpected ACP request \(request)")
                return []
            }
        }
        let client = ACPClient(transport: transport)
        await #expect(throws: ACPError.rejected("The agent did not list that main chat in the paired workspace.")) {
            try await client.validatePairing(sessionID: "pinned-main", cwd: "/paired-workspace")
        }
        await client.close()
    }

    @Test @MainActor func optionalACPListingRestoresOnlyLocallyKnownSideChats() async throws {
        let transport = ScriptedTransport { request in
            let id = try #require(request["id"])
            switch request["method"]?.string {
            case "initialize":
                return [.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": [
                    "loadSession": .boolean(true)
                ]])]
            case "session/list":
                Issue.record("The model must not send an unadvertised session/list request.")
                return [.failure(id, code: -32601, message: "Not advertised")]
            case "session/load":
                #expect(request["params"]?["sessionId"] == "previously-opened")
                #expect(request["params"]?["cwd"] == "/paired-workspace")
                return [.reply(id, result: [:])]
            default:
                Issue.record("Unexpected ACP request \(request)")
                return []
            }
        }
        let model = AgentChatModel(target: .init(id: "target", name: "Generic ACP", mainSessionID: "pinned-main",
                                                  cwd: "/paired-workspace"), recentSideChats: {
            [("previously-opened", "Release notes")]
        }, connect: { ACPClient(transport: transport) })
        #expect(await model.openSavedChat("previously-opened"))
        #expect(model.selectedID == "previously-opened")
        #expect(model.listError == nil)
        #expect(model.sessions.map(\.id) == ["previously-opened"])
        await model.open("unlisted")
        #expect(model.selectedID == "previously-opened")
    }
}

struct ScriptedTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let script: @Sendable (JSON) throws -> [JSON]

    init(script: @escaping @Sendable (JSON) throws -> [JSON]) {
        (incoming, output) = AsyncThrowingStream.makeStream()
        self.script = script
    }

    func send(_ message: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: message)
        for response in try script(request) {
            output.yield(try JSONEncoder().encode(response))
        }
    }
}

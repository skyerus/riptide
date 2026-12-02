import Foundation
import Testing
@testable import RiptideCore

struct SubscriptionUsageTests {
    @Test func acpCompactionUpdateHandlesAutoCompactionLifecycleAndClearsStaleContext() async throws {
        let transport = MockACPUsageTransport(advertisesUsage: false)
        let client = ACPClient(transport: transport)
        let model = await MainActor.run {
            AgentChatModel(
                target: AgentTarget(id: "antigravity", name: "Antigravity", mainSessionID: "ag-1", cwd: "/proj"),
                client: client
            )
        }
        await model.showMain()

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "usage_update",
            "used": .integer(118_000),
            "size": .integer(128_000)
        ])
        try await waitUntil { await MainActor.run { model.selected.context?.used == 118_000 } }

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-auto-1",
            "status": "in_progress",
            "_meta": ["startedAtMs": .integer(1_000)]
        ])
        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "compaction_summary_chunk",
            "compactionId": "cmp-auto-1",
            "content": ["type": "text", "text": "Compacting earlier turns..."]
        ])
        try await waitUntil { await MainActor.run { model.selected.transcript.activeCompaction?.id == "cmp-auto-1" } }
        let running = await MainActor.run { model.selected.transcript.activeCompaction }
        #expect(running?.isRunning == true)

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-auto-1",
            "status": "completed",
            "_meta": ["startedAtMs": .integer(1_000), "completedAtMs": .integer(9_000)]
        ])
        try await waitUntil {
            await MainActor.run {
                model.selected.transcript.activeCompaction == nil
                    && model.selected.context == nil
                    && model.selected.compactionRevision == 1
            }
        }
        let entries = await MainActor.run { model.selected.transcript.entries }
        let completed = entries.compactMap { entry -> ContextCompaction? in
            if case .contextCompaction(let compaction) = entry.content { return compaction }
            return nil
        }
        #expect(completed.count == 1)
        #expect(completed.first?.id == "cmp-auto-1")
        #expect(completed.first?.state == .completed(elapsed: 8))

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "usage_update",
            "used": .integer(22_400),
            "size": .integer(128_000)
        ])
        try await waitUntil { await MainActor.run { model.selected.context?.used == 22_400 } }
    }

    @Test func acpCompactionUpdateHandlesCancelledAndFailedStates() async throws {
        let transport = MockACPUsageTransport(advertisesUsage: false)
        let client = ACPClient(transport: transport)
        let model = await MainActor.run {
            AgentChatModel(
                target: AgentTarget(id: "antigravity", name: "Antigravity", mainSessionID: "ag-1", cwd: "/proj"),
                client: client
            )
        }
        await model.showMain()

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-cancel",
            "status": "in_progress"
        ])
        try await waitUntil { await MainActor.run { model.selected.transcript.activeCompaction?.id == "cmp-cancel" } }

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-cancel",
            "status": "cancelled"
        ])
        try await waitUntil { await MainActor.run { model.selected.transcript.activeCompaction == nil } }
        let entriesAfterCancel = await MainActor.run { model.selected.transcript.entries }
        #expect(entriesAfterCancel.allSatisfy {
            if case .contextCompaction = $0.content { return false }
            return true
        })

        await transport.emitSessionUpdate("ag-1", update: [
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-fail",
            "status": "failed",
            "error": "Quota exhausted"
        ])
        try await waitUntil {
            await MainActor.run {
                model.selected.transcript.entries.contains {
                    if case .contextCompaction(let c) = $0.content { return c.id == "cmp-fail" }
                    return false
                }
            }
        }
        let failed = await MainActor.run {
            model.selected.transcript.entries.compactMap { entry -> ContextCompaction? in
                if case .contextCompaction(let c) = entry.content, c.id == "cmp-fail" { return c }
                return nil
            }.first
        }
        #expect(failed?.state == .failed(message: "Quota exhausted"))
    }

    @Test func acpReplayIgnoresIncompleteCompactionAndPreservesCompleted() async throws {
        let transport = MockACPUsageTransport(advertisesUsage: false, replayedUpdates: [
            [
                "sessionUpdate": "compaction_update",
                "compactionId": "cmp-stale-running",
                "status": "in_progress"
            ],
            [
                "sessionUpdate": "compaction_update",
                "compactionId": "cmp-done",
                "status": "completed",
                "_meta": ["startedAtMs": .integer(1_000), "completedAtMs": .integer(9_000)]
            ]
        ])
        let client = ACPClient(transport: transport)
        let opened = try await client.load(sessionID: "ag-1", cwd: "/proj")
        let compactions = opened.events.compactMap { event -> ContextCompaction? in
            if case .contextCompaction(_, let compaction) = event { return compaction }
            return nil
        }
        #expect(compactions.count == 1)
        #expect(compactions.first?.id == "cmp-done")
        #expect(compactions.first?.state == .completed(elapsed: nil))
    }

    @Test func acpSubscriptionUsageIsolatesSnapshotsPerExecutionRuntime() async throws {
        let transport = MockACPUsageTransport(advertisesUsage: true)
        let client = ACPClient(transport: transport)
        let model = await MainActor.run {
            AgentChatModel(
                target: AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "ag-1", cwd: "/proj"),
                client: client
            )
        }
        await model.showMain()
        let supportsUsage = await MainActor.run { model.selected.supportsUsage }
        #expect(supportsUsage)

        let antigravity = try await model.loadSubscriptionUsage(runtimeID: "antigravity_acp")
        #expect(antigravity.providerName == "Antigravity")
        #expect(antigravity.planLabel == "Google AI Ultra")
        #expect(antigravity.windows.count == 3)
        #expect(antigravity.orderedWindows(forModel: "claude-opus-4-6").first?.id == "claude-5h")
        #expect(antigravity.primaryConstraint(forModel: "gemini-4-neon")?.id == "gemini-pro-5h")

        let codex = try await model.loadSubscriptionUsage(runtimeID: "codex_app_server")
        #expect(codex.providerName == "Codex")
        #expect(codex.planLabel == "ChatGPT Plus")
        #expect(codex.windows.count == 2)

        let cachedAG = await MainActor.run { model.selected.subscriptionUsage(forRuntime: "antigravity_acp") }
        let cachedCodex = await MainActor.run { model.selected.subscriptionUsage(forRuntime: "codex_app_server") }
        #expect(cachedAG?.providerName == "Antigravity")
        #expect(cachedCodex?.providerName == "Codex")
    }

    @Test func acpWithoutUsageCapabilityReportsUnsupported() async throws {
        let transport = MockACPUsageTransport(advertisesUsage: false)
        let client = ACPClient(transport: transport)
        let snapshot = try await client.subscriptionUsage(sessionID: "ag-1")
        #expect(!snapshot.isAvailable)
        #expect(snapshot.unavailableReason == .unsupported)
    }

    @Test func codexRateLimitsConvertToSubscriptionUsageSnapshot() throws {
        let raw: JSON = [
            "limitName": "Codex",
            "primary": ["usedPercent": .number(32), "windowDurationMins": .integer(300), "resetsAt": .integer(1_800_000_000)],
            "secondary": ["usedPercent": .number(12), "windowDurationMins": .integer(10_080), "resetsAt": .integer(1_800_500_000)]
        ]
        let primary = try #require(CodexRateLimit(bucketID: "codex", window: "primary", snapshot: raw))
        let secondary = try #require(CodexRateLimit(bucketID: "codex", window: "secondary", snapshot: raw))
        let snapshot = SubscriptionUsageSnapshot(codexRateLimits: [primary, secondary], planLabel: "ChatGPT Plus")
        #expect(snapshot.providerName == "Codex")
        #expect(snapshot.planLabel == "ChatGPT Plus")
        #expect(snapshot.windows.count == 2)
        #expect(snapshot.windows[0].kind == .session)
        #expect(snapshot.windows[0].remainingPercent == 68)
        #expect(snapshot.windows[1].kind == .weekly)
        #expect(snapshot.windows[1].remainingPercent == 88)
        #expect(snapshot.primaryConstraint()?.id == "codex:primary")
    }

    @Test func windowMatchesDisplayNamesAndIgnoresEpochZeroReset() throws {
        let raw: JSON = [
            "providerName": "Antigravity",
            "checkedAt": "2026-12-02T12:00:00Z",
            "windows": .array([
                [
                    "id": "gemini-5h",
                    "kind": "session",
                    "label": "Session",
                    "group": "Gemini Models",
                    "usedPercent": .number(45),
                    "windowDurationMins": .integer(300),
                    "resetsAt": "1970-01-01T00:00:00Z",
                    "modelIds": .array(["Gemini 4 Neon", "Orchestrator (Neon)"])
                ]
            ])
        ]
        let snapshot = try #require(SubscriptionUsageSnapshot(wire: raw))
        let window = try #require(snapshot.windows.first)
        #expect(window.resetsAt == nil)
        #expect(window.applies(toModel: "gemini-4-neon"))
        #expect(window.applies(toModel: "google:gemini-4-neon"))
        #expect(!window.applies(toModel: "claude-opus-5-5"))
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @escaping @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Condition was not satisfied within timeout.")
    }
}

private actor MockACPUsageTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let advertisesUsage: Bool
    private let replayedUpdates: [JSON]

    init(advertisesUsage: Bool, replayedUpdates: [JSON] = []) {
        (incoming, output) = AsyncThrowingStream.makeStream()
        self.advertisesUsage = advertisesUsage
        self.replayedUpdates = replayedUpdates
    }

    deinit { output.finish() }

    func emitSessionUpdate(_ sessionID: String, update: JSON) {
        emit(.notification("session/update", params: ["sessionId": .string(sessionID), "update": update]))
    }

    func send(_ message: Data) async throws {
        let packet = try JSONDecoder().decode(JSON.self, from: message)
        guard let id = packet["id"], let method = packet["method"]?.string else { return }
        switch method {
        case "initialize":
            var meta: [String: JSON] = ["riptide.app/attachments": .integer(1)]
            if advertisesUsage { meta["riptide.app/usage"] = .integer(1) }
            emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": ["loadSession": .boolean(true), "_meta": .object(meta)]
            ]))
        case "session/load":
            let sessionID = packet["params"]?["sessionId"]?.string ?? "ag-1"
            for update in replayedUpdates {
                emitSessionUpdate(sessionID, update: update)
            }
            emit(.reply(id, result: [:]))
        case "_riptide/usage/read":
            let runtime = packet["params"]?["runtime"]?.string
            if runtime == "codex_app_server" {
                emit(.reply(id, result: [
                    "providerName": "Codex",
                    "planLabel": "ChatGPT Plus",
                    "checkedAt": "2026-12-02T11:00:00Z",
                    "windows": .array([
                        ["id": "codex:primary", "kind": "session", "label": "Session", "usedPercent": .number(32), "windowDurationMins": .integer(300)],
                        ["id": "codex:secondary", "kind": "weekly", "label": "Weekly", "usedPercent": .number(12), "windowDurationMins": .integer(10_080)]
                    ])
                ]))
                return
            }
            emit(.reply(id, result: [
                "providerName": "Antigravity",
                "planLabel": "Google AI Ultra",
                "checkedAt": "2026-12-02T11:00:00Z",
                "windows": .array([
                    [
                        "id": "gemini-pro-5h",
                        "kind": "session",
                        "label": "Gemini Pro · 5h",
                        "group": "Gemini Pro",
                        "usedPercent": .number(25),
                        "windowDurationMins": .integer(300),
                        "modelIds": .array(["gemini-4-neon"])
                    ],
                    [
                        "id": "gemini-flash-5h",
                        "kind": "session",
                        "label": "Gemini Flash · 5h",
                        "group": "Gemini Flash",
                        "remainingFraction": .number(0.9),
                        "windowDurationMins": .integer(300),
                        "modelIds": .array(["gemini-3-flash-preview"])
                    ],
                    [
                        "id": "claude-5h",
                        "kind": "session",
                        "label": "Claude · 5h",
                        "group": "Partner Models",
                        "remainingPercent": .number(18),
                        "windowDurationMins": .integer(300),
                        "modelIds": .array(["claude-opus-4-6"])
                    ]
                ])
            ]))
        default:
            emit(.failure(id, code: -32601, message: "Method not found"))
        }
    }

    private func emit(_ json: JSON) {
        if let data = try? JSONEncoder().encode(json) { output.yield(data) }
    }
}

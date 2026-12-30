import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import RiptideCore

@MainActor
struct HistoryIntegrityTests {
    private let target = AgentTarget.demos[0]

    private func checkpoint(rows: Int, digit: Character) throws -> ChatHistoryCheckpoint {
        let wire: JSON = ["rows": .integer(rows), "digest": .string(String(repeating: digit, count: 64))]
        return try #require(ChatHistoryCheckpoint(wire: wire))
    }

    private func messageUpdate(_ kind: String, id: String, text: String) -> JSON {
        [
            "sessionUpdate": .string(kind),
            "messageId": .string(id),
            "content": ["type": "text", "text": .string(text)]
        ]
    }

    private func cacheFileURL(root: URL, workspace: String, chat: String) -> URL {
        func hash(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return root.appending(path: hash(workspace)).appending(path: hash(chat))
    }

    @Test func legacyV1ChatHistoryCacheIsEvictedOnReadAndSelfHealsWithFullReload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let chat = target.mainSessionID
        let cache = ChatHistoryCache(workspace: target.id, root: root)
        let cp = try checkpoint(rows: 2260, digit: "a")

        // Write a raw legacy v1 cache file (no schemaVersion or verifiedUpdateCount),
        // simulating a device whose cache was poisoned with a truncated prefix paired
        // with the latest checkpoint before replay count verification existed.
        let legacyPayload: JSON = [
            "checkpoint": cp.wire,
            "updates": .array([
                messageUpdate("user_message_chunk", id: "1", text: "Do that then"),
            ]),
        ]
        let fileURL = cacheFileURL(root: root, workspace: target.id, chat: chat)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(legacyPayload).write(to: fileURL)

        // Reading rejects and deletes the unverified legacy file instead of trusting it.
        #expect(cache.read(chat) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Opening the chat sends NO poisoned checkpoint and restores the full conversation.
        let fullUpdates = [
            messageUpdate("user_message_chunk", id: "1", text: "Do that then"),
            messageUpdate("agent_message_chunk", id: "2", text: "Finished Nov 27 turn"),
            messageUpdate("user_message_chunk", id: "3", text: "Latest Dec 17 message"),
            messageUpdate("agent_message_chunk", id: "4", text: "Latest Dec 17 reply"),
        ]
        let transport = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(
                checkpoint: cp,
                reuseHistory: false,
                emittedUpdates: fullUpdates,
                advertisedHistoryUpdateCount: fullUpdates.count
            ),
        ])
        let model = AgentChatModel(target: target, historyCache: cache) {
            ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: true)
        }
        await model.showMain()

        #expect(model.selected.loaded)
        #expect(await transport.receivedCheckpoints == [nil])
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.user, "Do that then"),
            .message(.assistant, "Finished Nov 27 turn"),
            .message(.user, "Latest Dec 17 message"),
            .message(.assistant, "Latest Dec 17 reply"),
        ])

        let persisted = try #require(cache.read(chat))
        #expect(persisted.schemaVersion == ChatHistorySnapshot.currentSchemaVersion)
        #expect(persisted.verifiedUpdateCount == fullUpdates.count)
        #expect(persisted.updates.count == fullUpdates.count)
    }

    @Test func tamperedV2CacheWithMismatchedVerifiedUpdateCountIsEvictedOnRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let chat = target.mainSessionID
        let cache = ChatHistoryCache(workspace: target.id, root: root)
        let cp = try checkpoint(rows: 10, digit: "b")
        let tampered = ChatHistorySnapshot(
            checkpoint: cp,
            updates: [messageUpdate("user_message_chunk", id: "1", text: "Only one")],
            verifiedUpdateCount: 10
        )
        let fileURL = cacheFileURL(root: root, workspace: target.id, chat: chat)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(tampered).write(to: fileURL)

        #expect(cache.read(chat) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func truncatedResumeStreamIsRejectedNeverCachedAndAutoRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let chat = target.mainSessionID
        let cache = ChatHistoryCache(workspace: target.id, root: root)
        let cp = try checkpoint(rows: 4, digit: "c")
        let fullUpdates = [
            messageUpdate("user_message_chunk", id: "1", text: "Nov 27 prompt"),
            messageUpdate("agent_message_chunk", id: "2", text: "Nov 27 reply"),
            messageUpdate("user_message_chunk", id: "3", text: "Dec 17 prompt"),
            messageUpdate("agent_message_chunk", id: "4", text: "Dec 17 reply"),
        ]

        // Connection 1 drops half the history stream (only 2 updates arrive while host stamped 4).
        let truncatedTransport = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(
                checkpoint: cp,
                reuseHistory: false,
                emittedUpdates: Array(fullUpdates.prefix(2)),
                advertisedHistoryUpdateCount: fullUpdates.count
            ),
        ])
        // Connection 2 serves the complete transcript cleanly via fallback `session/load`.
        let recoveryTransport = ScriptedResumeTransport(
            sessionID: chat,
            scripts: [],
            sessionLoadUpdates: fullUpdates
        )
        let transports = Mutex<[ScriptedResumeTransport]>([truncatedTransport, recoveryTransport])
        let model = AgentChatModel(target: target, historyCache: cache) {
            let next = transports.withLock { $0.removeFirst() }
            return ACPClient(transport: next, restrictedSSH: true, requestsFastResume: true)
        }

        await model.showMain()

        #expect(model.selected.loaded)
        #expect(model.selected.error == nil)
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.user, "Nov 27 prompt"),
            .message(.assistant, "Nov 27 reply"),
            .message(.user, "Dec 17 prompt"),
            .message(.assistant, "Dec 17 reply"),
        ])
        // Truncated fast-resume response must never have been written to ChatHistoryCache.
        #expect(cache.read(chat) == nil)
        #expect(await recoveryTransport.sessionLoadCount == 1)
    }

    @Test func truncatedDeltaResumeEvictsStaleCacheAndRecoversWithFullReload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let chat = target.mainSessionID
        let cache = ChatHistoryCache(workspace: target.id, root: root)
        let cpOld = try checkpoint(rows: 2, digit: "a")
        let cpNew = try checkpoint(rows: 4, digit: "b")
        let oldUpdates = [
            messageUpdate("user_message_chunk", id: "1", text: "Old prompt"),
            messageUpdate("agent_message_chunk", id: "2", text: "Old reply"),
        ]
        let newUpdates = [
            messageUpdate("user_message_chunk", id: "3", text: "New prompt"),
            messageUpdate("agent_message_chunk", id: "4", text: "New reply"),
        ]
        cache.write(ChatHistorySnapshot(checkpoint: cpOld, updates: oldUpdates), chat: chat)
        try await waitUntil { cache.read(chat) != nil }

        // First connection returns a broken delta (advertises 2 delta updates, only 1 arrives).
        let brokenDelta = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(
                checkpoint: cpNew,
                reuseHistory: true,
                emittedUpdates: Array(newUpdates.prefix(1)),
                advertisedHistoryUpdateCount: 2
            ),
        ])
        // Second connection receives NO stale checkpoint (evicted) and serves the full transcript.
        let cleanFull = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(
                checkpoint: cpNew,
                reuseHistory: false,
                emittedUpdates: oldUpdates + newUpdates,
                advertisedHistoryUpdateCount: 4
            ),
        ])
        let transports = Mutex<[ScriptedResumeTransport]>([brokenDelta, cleanFull])
        let model = AgentChatModel(target: target, historyCache: cache) {
            let next = transports.withLock { $0.removeFirst() }
            return ACPClient(transport: next, restrictedSSH: true, requestsFastResume: true)
        }

        await model.showMain()

        #expect(model.selected.loaded)
        #expect(await brokenDelta.receivedCheckpoints == [cpOld.wire])
        #expect(await cleanFull.receivedCheckpoints == [nil])
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.user, "Old prompt"),
            .message(.assistant, "Old reply"),
            .message(.user, "New prompt"),
            .message(.assistant, "New reply"),
        ])
        let persisted = try #require(cache.read(chat))
        #expect(persisted.checkpoint == cpNew)
        #expect(persisted.updates.count == 4)
    }

    @Test func invalidReuseHistoryInvariantsAreRejected() async throws {
        let chat = target.mainSessionID
        let cp5 = try checkpoint(rows: 5, digit: "a")
        let cp3 = try checkpoint(rows: 3, digit: "b")
        let cached = ChatHistorySnapshot(
            checkpoint: cp5,
            updates: [messageUpdate("user_message_chunk", id: "1", text: "Cached")]
        )

        // 1. reuseHistory=true when no cache was provided.
        let noCacheTransport = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(checkpoint: cp5, reuseHistory: true, emittedUpdates: [], advertisedHistoryUpdateCount: 0),
        ])
        let client1 = ACPClient(transport: noCacheTransport, restrictedSSH: true, requestsFastResume: true)
        await #expect(throws: ACPError.historyIncomplete) {
            _ = try await client1.load(sessionID: chat, cwd: target.cwd, cachedHistory: nil, fastResume: true)
        }

        // 2. reuseHistory=true with unchanged checkpoint yet non-empty delta.
        let extraDeltaTransport = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(
                checkpoint: cp5,
                reuseHistory: true,
                emittedUpdates: [messageUpdate("agent_message_chunk", id: "2", text: "Stray")],
                advertisedHistoryUpdateCount: 1
            ),
        ])
        let client2 = ACPClient(transport: extraDeltaTransport, restrictedSSH: true, requestsFastResume: true)
        await #expect(throws: ACPError.historyIncomplete) {
            _ = try await client2.load(sessionID: chat, cwd: target.cwd, cachedHistory: cached, fastResume: true)
        }

        // 3. reuseHistory=true with changed checkpoint whose row count shrank (3 < 5).
        let shrunkRowsTransport = ScriptedResumeTransport(sessionID: chat, scripts: [
            .init(
                checkpoint: cp3,
                reuseHistory: true,
                emittedUpdates: [messageUpdate("agent_message_chunk", id: "2", text: "Shrunk")],
                advertisedHistoryUpdateCount: 1
            ),
        ])
        let client3 = ACPClient(transport: shrunkRowsTransport, restrictedSSH: true, requestsFastResume: true)
        await #expect(throws: ACPError.historyIncomplete) {
            _ = try await client3.load(sessionID: chat, cwd: target.cwd, cachedHistory: cached, fastResume: true)
        }
    }

    @Test func reconciliationNeverPoisonsHistoryCacheWithShorterOrActiveTurnResponse() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let chat = target.mainSessionID
        let cache = ChatHistoryCache(workspace: target.id, root: root)
        let cp1 = try checkpoint(rows: 4, digit: "a")
        let cp2 = try checkpoint(rows: 6, digit: "b")
        let cp3 = try checkpoint(rows: 7, digit: "c")

        let fullUpdates = [
            messageUpdate("user_message_chunk", id: "1", text: "Turn 1 user"),
            messageUpdate("agent_message_chunk", id: "2", text: "Turn 1 assistant"),
            messageUpdate("user_message_chunk", id: "3", text: "Turn 2 user"),
            messageUpdate("agent_message_chunk", id: "4", text: "Turn 2 assistant"),
        ]
        let truncatedUpdates = Array(fullUpdates.prefix(2))

        let transport = ScriptedResumeTransport(sessionID: chat, scripts: [
            // Initial load -> 4 messages at cp1.
            .init(checkpoint: cp1, reuseHistory: false, emittedUpdates: fullUpdates, advertisedHistoryUpdateCount: 4),
            // Reconciliation 1 -> active turn (turnWorking: true) with a new checkpoint cp2: must NOT overwrite cache!
            .init(checkpoint: cp2, reuseHistory: false, emittedUpdates: fullUpdates, advertisedHistoryUpdateCount: 4, turnWorking: true),
            // Reconciliation 2 -> shorter/truncated 2-message response at cp3: must NOT overwrite transcript or cache!
            .init(checkpoint: cp3, reuseHistory: false, emittedUpdates: truncatedUpdates, advertisedHistoryUpdateCount: 2, turnWorking: false),
        ])
        let model = AgentChatModel(target: target, historyCache: cache) {
            ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: true)
        }

        await model.showMain()
        #expect(model.selected.loaded)
        try await waitUntil { cache.read(chat)?.checkpoint == cp1 }

        // Active-turn reconciliation must leave cache untouched at cp1.
        await model.reconcileLoadedSession(chat, force: true)
        #expect(cache.read(chat)?.checkpoint == cp1)
        #expect(model.selected.transcript.entries.count == 4)

        // Shorter reconciliation (2 messages < 4 existing) must reject BOTH transcript and cache overwrite!
        await model.reconcileLoadedSession(chat, expectCompletedReply: true, force: true)
        #expect(model.selected.transcript.entries.count == 4)
        #expect(cache.read(chat)?.checkpoint == cp1)
        #expect(cache.read(chat)?.updates.count == 4)
    }

    @Test func cancelledFastResumeBlocksOverlappingResumeUntilOrphanedResponseDrains() async throws {
        let chat = target.mainSessionID
        let cp1 = try checkpoint(rows: 2, digit: "a")
        let cp2 = try checkpoint(rows: 3, digit: "b")
        let transport = GatedResumeTransport(sessionID: chat, firstCheckpoint: cp1, secondCheckpoint: cp2)
        let client = ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: true)

        _ = try await client.warmInitialize()
        let firstTask = Task {
            try await client.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil)
        }
        try await waitUntil { await transport.firstResumeStarted }
        firstTask.cancel()
        _ = try? await firstTask.value

        // While the cancelled first resume is still draining on the wire, a second fastResumeHistory
        // on the same client must return nil instead of interleaving stray notifications.
        let overlapped = try await client.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil)
        #expect(overlapped == nil)
        #expect(await transport.resumeRequests == 1)

        // Once the orphaned first response finishes on the wire, subsequent resumes work cleanly.
        try await transport.finishFirstResume()
        try await waitUntil {
            let resumed = try? await client.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil)
            return resumed?.historySnapshot?.checkpoint == cp2
        }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !(await condition()) {
            guard clock.now < deadline else { throw ACPError.rejected("Condition did not settle in time.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    @Test func disconnectClearsCancelledOpeningsAndPreventsStaleDeferFromClobberingReplacement() async throws {
        let chat = target.mainSessionID
        let firstTransport = GatedLoadTransport(sessionID: chat, replyText: "Stale connection reply", listedTitle: "Stale")
        let secondTransport = GatedLoadTransport(sessionID: chat, replyText: "Fresh connection reply", listedTitle: "Fresh")
        let transports = Mutex<[GatedLoadTransport]>([firstTransport, secondTransport])

        let model = AgentChatModel(target: target) {
            let next = transports.withLock { list -> GatedLoadTransport in
                precondition(!list.isEmpty)
                return list.removeFirst()
            }
            return ACPClient(transport: next, restrictedSSH: true, requestsFastResume: false)
        }

        // 1. Start opening on connection 1 and wait until session/load is parked in flight.
        let firstOpen = Task { await model.showMain() }
        for _ in 0..<200 where !(await firstTransport.loadStarted) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await firstTransport.loadStarted)

        // 2. Disconnect and immediately start a replacement open before task 1 unwinds.
        model.disconnect()
        let secondOpen = Task { await model.showMain() }
        for _ in 0..<200 where !(await secondTransport.loadStarted) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await secondTransport.loadStarted)

        // 3. Let cancelled task 1 finish unwinding — its defer MUST NOT erase task 2 from `openings`.
        await firstOpen.value
        let joinedOpen = Task { await model.showMain() }
        try await Task.sleep(for: .milliseconds(20))
        // Because task 2 stayed registered in `openings`, joinedOpen coalesced onto task 2 (1 load total).
        #expect(await secondTransport.loadCount == 1)

        // 4. Release connection 2's load and verify the fresh transcript loaded cleanly.
        try await secondTransport.releaseLoad()
        await secondOpen.value
        await joinedOpen.value

        #expect(model.selected.loaded)
        #expect(await secondTransport.loadCount == 1)
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.assistant, "Fresh connection reply"),
        ])

        // 5. Verify catalogRefresh token safety across disconnect + immediate replacement refresh.
        let refresh1Transport = GatedLoadTransport(sessionID: chat, replyText: "", listedTitle: "Old Side Chat")
        let refresh2Transport = GatedLoadTransport(sessionID: chat, replyText: "", listedTitle: "New Side Chat")
        transports.withLock { $0 = [refresh1Transport, refresh2Transport] }
        model.disconnect()

        let refresh1 = Task { await model.refreshSessions() }
        for _ in 0..<200 where !(await refresh1Transport.listStarted) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await refresh1Transport.listStarted)

        model.disconnect()
        let refresh2 = Task { await model.refreshSessions() }
        for _ in 0..<200 where !(await refresh2Transport.listStarted) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await refresh1.value
        // Stale refresh1 unwinding must NOT prematurely flip refreshingList to false while refresh2 is active.
        #expect(model.refreshingList)

        try await refresh2Transport.releaseList()
        await refresh2.value
        #expect(!model.refreshingList)
        #expect(model.sessions.contains(where: { $0.title == "New Side Chat" }))
    }

    @Test func timedOutAndUnansweredCancelledFastResumesReleaseInflightLockSoSubsequentResumesRecover() async throws {
        let chat = target.mainSessionID
        let cp1 = try checkpoint(rows: 2, digit: "a")
        let cp2 = try checkpoint(rows: 3, digit: "b")

        // 1. Timed-out resume (server never replies to request 1) clears inflightResumeIDs immediately.
        let timeoutTransport = GatedResumeTransport(sessionID: chat, firstCheckpoint: cp1, secondCheckpoint: cp2)
        let timeoutClient = ACPClient(
            transport: timeoutTransport,
            restrictedSSH: true,
            requestsFastResume: true,
            requestTimeout: .milliseconds(40)
        )
        _ = try await timeoutClient.warmInitialize()
        await #expect(throws: ACPError.self) {
            _ = try await timeoutClient.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil)
        }
        // Immediately after timeout, a subsequent resume MUST NOT be permanently wedged!
        let recoveredAfterTimeout = try await timeoutClient.fastResumeHistory(
            sessionID: chat,
            cwd: target.cwd,
            cachedHistory: nil
        )
        #expect(recoveredAfterTimeout?.historySnapshot?.checkpoint == cp2)
        #expect(await timeoutTransport.resumeRequests == 2)
        await timeoutClient.close()

        // 2. Cancelled resume whose response is NEVER answered on the wire clears after orphanResumeDrainTimeout.
        let cancelTransport = GatedResumeTransport(sessionID: chat, firstCheckpoint: cp1, secondCheckpoint: cp2)
        let cancelClient = ACPClient(
            transport: cancelTransport,
            restrictedSSH: true,
            requestsFastResume: true,
            orphanResumeDrainTimeout: .milliseconds(45)
        )
        _ = try await cancelClient.warmInitialize()
        let cancelled = Task {
            try await cancelClient.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil)
        }
        try await waitUntil { await cancelTransport.firstResumeStarted }
        cancelled.cancel()
        _ = try? await cancelled.value

        // Immediately after cancellation, overlapping resume is still guarded while orphan drains.
        #expect(try await cancelClient.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil) == nil)

        // Once the bounded orphan drain window expires without any server reply, fast resume self-heals.
        try await waitUntil {
            let resumed = try? await cancelClient.fastResumeHistory(sessionID: chat, cwd: target.cwd, cachedHistory: nil)
            return resumed?.historySnapshot?.checkpoint == cp2
        }
        #expect(await cancelTransport.resumeRequests == 2)
        await cancelClient.close()
    }

    @Test func asyncCacheHydrationPrefersFresherCacheWithoutBlockingMainActor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "async-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let chat = target.mainSessionID
        let historyCache = ChatHistoryCache(workspace: target.id, root: root.appending(path: "history"))
        let snapshotCache = WorkspaceSnapshotCache(workspace: target.id, root: root.appending(path: "snapshots"))

        let cp = try checkpoint(rows: 1, digit: "c")
        let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newerDate = Date(timeIntervalSince1970: 1_700_000_500)
        let historyUpdate: JSON = [
            "sessionUpdate": "agent_message_chunk",
            "messageId": "hist-1",
            "content": ["type": "text", "text": "Fresher fast-history reply"],
        ]
        historyCache.write(ChatHistorySnapshot(checkpoint: cp, updates: [historyUpdate]), chat: chat, writtenAt: newerDate)

        var snapshotTranscript = Transcript()
        snapshotTranscript.appendCachedMessage(
            id: UUID(),
            messageID: "snap-1",
            role: .assistant,
            text: "Older snapshot reply",
            sender: nil,
            timestamp: olderDate
        )
        snapshotCache.saveTranscript(CachedChatTranscript(transcript: snapshotTranscript, savedAt: olderDate), for: chat)

        // Verify async reads on both caches succeed cleanly.
        let loadedAsyncSnapshot = await snapshotCache.loadTranscriptAsync(for: chat)
        #expect(loadedAsyncSnapshot?.snapshot.entries.count == 1)
        let loadedAsyncHistory = await historyCache.readAsync(chat)
        #expect(loadedAsyncHistory?.snapshot.checkpoint == cp)

        let transport = GatedLoadTransport(sessionID: chat, replyText: "Live reply", listedTitle: "Main")
        let model = AgentChatModel(
            target: target,
            historyCache: historyCache,
            snapshotCache: snapshotCache
        ) {
            ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: false)
        }
        // Start opening; load() awaits readCachedHistoryAsync + hydrateCachedTranscriptAsync.
        let openTask = Task { await model.showMain() }
        try await waitUntil { await transport.loadStarted }
        #expect(model.selected.hasDisplayHistory)
        try await transport.releaseLoad()
        await openTask.value
        #expect(model.selected.loaded)
        #expect(model.selected.transcript.entries.map(\.content) == [.message(.assistant, "Live reply")])
    }
}

private actor GatedLoadTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let sessionID: String
    private let replyText: String
    private let listedTitle: String
    private var pendingLoadID: JSON?
    private var pendingListID: JSON?
    private(set) var loadStarted = false
    private(set) var loadCount = 0
    private(set) var listStarted = false

    init(sessionID: String, replyText: String, listedTitle: String) {
        self.sessionID = sessionID
        self.replyText = replyText
        self.listedTitle = listedTitle
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    func close() async {
        output.finish()
    }

    func releaseLoad() throws {
        guard let id = pendingLoadID else { return }
        pendingLoadID = nil
        try emit(.notification("session/update", params: [
            "sessionId": .string(sessionID),
            "update": [
                "sessionUpdate": "agent_message_chunk",
                "messageId": "m-1",
                "content": ["type": "text", "text": .string(replyText)],
            ],
        ]))
        try emit(.reply(id, result: [:]))
    }

    func releaseList() throws {
        guard let id = pendingListID else { return }
        pendingListID = nil
        try emit(.reply(id, result: [
            "sessions": .array([
                [
                    "sessionId": "side-1",
                    "cwd": .string(AgentTarget.demos[0].cwd),
                    "title": .string(listedTitle),
                ],
            ]),
        ]))
    }

    func send(_ data: Data) throws {
        let request = try JSONDecoder().decode(JSON.self, from: data)
        let id = try #require(request["id"])
        switch request["method"]?.string {
        case "initialize":
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "sessionCapabilities": ["list": [:]],
                ],
            ]))
        case "session/load":
            loadCount += 1
            loadStarted = true
            pendingLoadID = id
        case "session/list":
            listStarted = true
            pendingListID = id
        default:
            try emit(.failure(id, code: -32601, message: "Unsupported"))
        }
    }

    private func emit(_ packet: JSON) throws {
        output.yield(try JSONEncoder().encode(packet))
    }
}

private actor ScriptedResumeTransport: ACPTransport {
    struct ResumeScript: Sendable {
        let checkpoint: ChatHistoryCheckpoint
        let reuseHistory: Bool
        let emittedUpdates: [JSON]
        let advertisedHistoryUpdateCount: Int?
        var turnWorking: Bool? = nil
    }

    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let sessionID: String
    private var scripts: [ResumeScript]
    private let sessionLoadUpdates: [JSON]
    private(set) var receivedCheckpoints: [JSON?] = []
    private(set) var sessionLoadCount = 0

    init(sessionID: String, scripts: [ResumeScript], sessionLoadUpdates: [JSON] = []) {
        self.sessionID = sessionID
        self.scripts = scripts
        self.sessionLoadUpdates = sessionLoadUpdates
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    func close() async {
        output.finish()
    }

    func send(_ data: Data) throws {
        let request = try JSONDecoder().decode(JSON.self, from: data)
        let id = try #require(request["id"])
        switch request["method"]?.string {
        case "initialize":
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "_meta": ["app.riptide.fastResume": .integer(1)],
                ],
            ]))
        case "_riptide/session/recent":
            try emit(.reply(id, result: ["updates": .array([])]))
        case "_riptide/session/resume":
            receivedCheckpoints.append(request["params"]?["checkpoint"])
            guard !scripts.isEmpty else {
                try emit(.failure(id, code: -32601, message: "No more resume scripts"))
                return
            }
            let script = scripts.removeFirst()
            for update in script.emittedUpdates {
                try emit(.notification("_riptide/session/history", params: [
                    "sessionId": .string(sessionID),
                    "update": update,
                ]))
            }
            if let turnWorking = script.turnWorking {
                try emit(.notification("session/update", params: [
                    "sessionId": .string(sessionID),
                    "update": [
                        "sessionUpdate": "session_info_update",
                        "_meta": ["app.riptide.turnWorking": .boolean(turnWorking)],
                    ],
                ]))
            }
            var result: [String: JSON] = [
                "checkpoint": script.checkpoint.wire,
                "reuseHistory": .boolean(script.reuseHistory),
            ]
            if let count = script.advertisedHistoryUpdateCount {
                result["historyUpdateCount"] = .integer(count)
            }
            try emit(.reply(id, result: .object(result)))
        case "session/load":
            sessionLoadCount += 1
            for update in sessionLoadUpdates {
                try emit(.notification("session/update", params: [
                    "sessionId": .string(sessionID),
                    "update": update,
                ]))
            }
            try emit(.reply(id, result: [:]))
        default:
            try emit(.failure(id, code: -32601, message: "Unsupported"))
        }
    }

    private func emit(_ packet: JSON) throws {
        output.yield(try JSONEncoder().encode(packet))
    }
}

private actor GatedResumeTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let sessionID: String
    private let firstCheckpoint: ChatHistoryCheckpoint
    private let secondCheckpoint: ChatHistoryCheckpoint
    private var firstResumeID: JSON?
    private(set) var firstResumeStarted = false
    private(set) var resumeRequests = 0

    init(sessionID: String, firstCheckpoint: ChatHistoryCheckpoint, secondCheckpoint: ChatHistoryCheckpoint) {
        self.sessionID = sessionID
        self.firstCheckpoint = firstCheckpoint
        self.secondCheckpoint = secondCheckpoint
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    func close() async {
        output.finish()
    }

    func finishFirstResume() throws {
        guard let id = firstResumeID else { return }
        firstResumeID = nil
        try emit(.notification("_riptide/session/history", params: [
            "sessionId": .string(sessionID),
            "update": [
                "sessionUpdate": "agent_message_chunk",
                "messageId": "orphan-1",
                "content": ["type": "text", "text": "Late orphaned chunk"],
            ],
        ]))
        try emit(.reply(id, result: [
            "checkpoint": firstCheckpoint.wire,
            "reuseHistory": .boolean(false),
            "historyUpdateCount": .integer(1),
        ]))
    }

    func send(_ data: Data) throws {
        let request = try JSONDecoder().decode(JSON.self, from: data)
        let id = try #require(request["id"])
        switch request["method"]?.string {
        case "initialize":
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "_meta": ["app.riptide.fastResume": .integer(1)],
                ],
            ]))
        case "_riptide/session/resume":
            resumeRequests += 1
            if resumeRequests == 1 {
                firstResumeID = id
                firstResumeStarted = true
            } else {
                try emit(.notification("_riptide/session/history", params: [
                    "sessionId": .string(sessionID),
                    "update": [
                        "sessionUpdate": "agent_message_chunk",
                        "messageId": "clean-1",
                        "content": ["type": "text", "text": "Clean resumed chunk"],
                    ],
                ]))
                try emit(.reply(id, result: [
                    "checkpoint": secondCheckpoint.wire,
                    "reuseHistory": .boolean(false),
                    "historyUpdateCount": .integer(1),
                ]))
            }
        default:
            try emit(.failure(id, code: -32601, message: "Unsupported"))
        }
    }

    private func emit(_ packet: JSON) throws {
        output.yield(try JSONEncoder().encode(packet))
    }
}

import Foundation
import Synchronization
import Testing
@testable import RiptideCore

@MainActor
struct InstantConnectTests {
    private let target = AgentTarget.demos[0]

    @Test func appWakeupClassifyMatchesTenSecondThreshold() {
        let now = Date(timeIntervalSince1970: 1_800_000_100)
        #expect(AppWakeupKind.classify(backgroundedAt: nil, now: now) == nil)
        #expect(AppWakeupKind.classify(backgroundedAt: now, now: now) == .probe)
        #expect(AppWakeupKind.classify(backgroundedAt: now.addingTimeInterval(-3), now: now) == .probe)
        #expect(AppWakeupKind.classify(backgroundedAt: now.addingTimeInterval(-9.99), now: now) == .probe)
        #expect(AppWakeupKind.classify(backgroundedAt: now.addingTimeInterval(-10), now: now) == .reconnect)
        #expect(AppWakeupKind.classify(backgroundedAt: now.addingTimeInterval(-45), now: now) == .reconnect)
        #expect(AppWakeupKind.classify(backgroundedAt: now.addingTimeInterval(-5), now: now, longBackgroundThreshold: 5) == .reconnect)
    }

    @Test func appWakeupReplacementDelayDialsImmediatelyPastDaemonPingTimeout() {
        let now = Date(timeIntervalSince1970: 1_800_000_100)
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: nil, now: now) == .milliseconds(120))
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: now, now: now) == .milliseconds(120))
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: now.addingTimeInterval(-9.99), now: now) == .milliseconds(120))
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: now.addingTimeInterval(-10), now: now) == .milliseconds(50))
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: now.addingTimeInterval(-19.99), now: now) == .milliseconds(50))
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: now.addingTimeInterval(-20), now: now) == .zero)
        #expect(AppWakeupKind.replacementDelay(backgroundedAt: now.addingTimeInterval(-300), now: now) == .zero)
    }

    @Test func reconnectBackoffScheduleAndCap() {
        #expect(ReconnectBackoff.delay(forAttempt: 0) == .milliseconds(500))
        #expect(ReconnectBackoff.delay(forAttempt: 1) == .milliseconds(500))
        #expect(ReconnectBackoff.delay(forAttempt: 2) == .milliseconds(1_500))
        #expect(ReconnectBackoff.delay(forAttempt: 3) == .seconds(3))
        #expect(ReconnectBackoff.delay(forAttempt: 4) == .seconds(6))
        #expect(ReconnectBackoff.delay(forAttempt: 5) == .seconds(10))
        #expect(ReconnectBackoff.delay(forAttempt: 6) == .seconds(15))
        #expect(ReconnectBackoff.delay(forAttempt: 25) == .seconds(15))
    }

    @Test func connectionPhasePropertiesAndReachabilityTransitions() {
        #expect(!ConnectionPhase.idle.isConnected)
        #expect(!ConnectionPhase.idle.isConnectingOrReconnecting)
        #expect(ConnectionPhase.idle.statusLabel == nil)

        #expect(ConnectionPhase.connecting.isConnectingOrReconnecting)
        #expect(ConnectionPhase.connecting.statusLabel == "Connecting…")

        #expect(ConnectionPhase.connected.isConnected)
        #expect(!ConnectionPhase.connected.isConnectingOrReconnecting)
        #expect(ConnectionPhase.connected.statusLabel == nil)

        #expect(ConnectionPhase.reconnecting(attempt: 1).isConnectingOrReconnecting)
        #expect(ConnectionPhase.reconnecting(attempt: 1).statusLabel == "Reconnecting…")
        #expect(ConnectionPhase.reconnecting(attempt: 3).statusLabel == "Reconnecting (3)…")

        #expect(ConnectionPhase.offline(nil).statusLabel == "Offline")
        #expect(ConnectionPhase.offline("Timed out").statusLabel == "Timed out")

        let wifi = NetworkPathSnapshot(isSatisfied: true, interfaceSignature: "wifi")
        let cellular = NetworkPathSnapshot(isSatisfied: true, interfaceSignature: "cellular")
        let offline = NetworkPathSnapshot(isSatisfied: false, interfaceSignature: "")

        #expect(!NetworkReachabilityMonitor.shouldNotifyRestored(from: nil, to: wifi))
        #expect(!NetworkReachabilityMonitor.shouldNotifyRestored(from: wifi, to: wifi))
        #expect(!NetworkReachabilityMonitor.shouldNotifyRestored(from: wifi, to: offline))
        #expect(NetworkReachabilityMonitor.shouldNotifyRestored(from: offline, to: wifi))
        #expect(NetworkReachabilityMonitor.shouldNotifyRestored(from: wifi, to: cellular))
    }

    @Test func workspaceSnapshotCacheRoundTripsShellTranscriptsAndManagementHelpers() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = WorkspaceSnapshotCache(workspace: target.id, root: root)
        let syncedAt = Date(timeIntervalSince1970: 1_800_000_500)
        let modelOption = SessionConfigOption(
            id: "model",
            name: "Model",
            category: .model,
            currentValue: "atlas",
            choices: [
                .init(id: "atlas", name: "Atlas"),
                .init(id: "atlas-mini", name: "Atlas Mini")
            ]
        )
        let shell = WorkspaceShellSnapshot(
            sessions: [
                CachedSessionSummary(
                    id: target.mainSessionID,
                    title: "Main Chat",
                    cwd: target.cwd,
                    lastActivityAt: syncedAt,
                    lastMessagePreview: "Ready whenever you are."
                ),
                CachedSessionSummary(
                    id: "side-1",
                    title: "Release checklist",
                    cwd: target.cwd,
                    nativeSessionKey: "agent:hermes:side-1",
                    lastActivityAt: syncedAt.addingTimeInterval(-60),
                    lastMessagePreview: "Ship it."
                )
            ],
            lastModelName: "Atlas",
            lastConfigOptions: [modelOption],
            updatedAt: syncedAt
        )
        cache.saveShell(shell)
        #expect(cache.loadShell() == shell)

        var transcript = Transcript()
        let firstDate = Date(timeIntervalSince1970: 1_800_000_000)
        let secondDate = Date(timeIntervalSince1970: 1_800_000_010)
        transcript.apply(.message(sessionID: target.mainSessionID, messageID: "u-1", role: .user, text: "Status?", timestamp: firstDate))
        transcript.apply(.tool(sessionID: target.mainSessionID, activity: ToolActivity(id: "t-1", title: "Check", status: "completed")))
        transcript.apply(.message(sessionID: target.mainSessionID, messageID: "a-1", role: .assistant, text: "All green.", timestamp: secondDate))

        cache.saveTranscript(transcript, for: target.mainSessionID, savedAt: syncedAt)
        let restored = try #require(cache.loadTranscript(for: target.mainSessionID))
        #expect(restored.entries.count == 3)
        #expect(restored.messages.count == 2)
        #expect(restored.messages.map(\.role) == [.user, .assistant])
        #expect(restored.messages.map(\.text) == ["Status?", "All green."])
        #expect(restored.messages.map(\.timestamp) == [firstDate, secondDate])

        let hydrated = restored.makeTranscript()
        #expect(hydrated.entries.map(\.id) == restored.entries.map(\.id))
        #expect(hydrated.entries.map(\.content) == transcript.entries.map(\.content))
        #expect(hydrated.entries.first?.receipt == .seen)
        #expect(hydrated.hasCompletedToolCalls)

        #expect(WorkspaceSnapshotCache.cachedChatCount(root: root) == 1)
        #expect(WorkspaceSnapshotCache.totalCacheBytes(root: root) > 0)

        cache.removeWorkspace()
        #expect(cache.loadShell() == nil)
        #expect(cache.loadTranscript(for: target.mainSessionID) == nil)
        #expect(WorkspaceSnapshotCache.cachedChatCount(root: root) == 0)

        cache.saveTranscript(transcript, for: "chat-a")
        cache.saveTranscript(transcript, for: "chat-b")
        #expect(WorkspaceSnapshotCache.cachedChatCount(root: root) == 2)
        WorkspaceSnapshotCache.clearAllCaches(root: root)
        #expect(WorkspaceSnapshotCache.cachedChatCount(root: root) == 0)
        #expect(WorkspaceSnapshotCache.totalCacheBytes(root: root) == 0)
    }

    @Test func probeLivenessDetectsAliveErrorAndZombieSockets() async throws {
        // 1. Live socket without session/list still answers _riptide/ping with -32601 -> alive!
        let liveWithoutList = ProbeTestTransport(supportsList: false, behavior: .respond)
        let liveClient = ACPClient(transport: liveWithoutList)
        try await liveClient.warmInitialize()
        #expect(await liveClient.probeLiveness(timeout: .milliseconds(300)))
        await liveClient.close()
        #expect(!(await liveClient.probeLiveness(timeout: .milliseconds(100))))

        // 2. Zombie socket that hangs after initialize -> returns false on timeout!
        let zombie = ProbeTestTransport(supportsList: true, behavior: .hangAfterInit)
        let zombieClient = ACPClient(transport: zombie)
        try await zombieClient.warmInitialize()
        #expect(!(await zombieClient.probeLiveness(timeout: .milliseconds(80))))
        await zombieClient.close()
    }

    @Test func agentChatModelHydratesInstantlyFromSnapshotCacheWithoutNetworkCalls() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = WorkspaceSnapshotCache(workspace: target.id, root: root)
        let syncedAt = Date(timeIntervalSince1970: 1_800_000_200)
        let messageID = UUID()
        let configOption = SessionConfigOption(
            id: "model",
            name: "Model",
            category: .model,
            currentValue: "atlas",
            choices: [.init(id: "atlas", name: "Atlas")]
        )
        cache.saveShell(WorkspaceShellSnapshot(
            sessions: [
                CachedSessionSummary(
                    id: "side-42",
                    title: "Design review",
                    cwd: target.cwd,
                    lastActivityAt: syncedAt,
                    lastMessagePreview: "Looks good to ship."
                )
            ],
            lastModelName: "Atlas",
            lastConfigOptions: [configOption],
            updatedAt: syncedAt
        ))
        cache.saveTranscript(CachedChatTranscript(
            messages: [
                CachedTranscriptMessage(id: messageID, messageID: "welcome", role: .assistant, text: "Cached main welcome.", timestamp: syncedAt)
            ],
            savedAt: syncedAt
        ), for: target.mainSessionID)

        let connectCalls = Mutex(0)
        let model = AgentChatModel(target: target, snapshotCache: cache) {
            connectCalls.withLock { $0 += 1 }
            return ACPClient(transport: ProbeTestTransport(supportsList: true, behavior: .respond))
        }

        // Zero network calls happened, yet sessions, transcript, config, and previews are ready immediately!
        #expect(connectCalls.withLock { $0 } == 0)
        #expect(model.sessions.map(\.id) == ["side-42"])
        #expect(model.lastSyncedAt == syncedAt)
        #expect(model.selected.hasDisplayHistory)
        #expect(model.selected.displayTranscript.entries.map(\.id) == [messageID])
        #expect(model.selected.displayTranscript.entries.map(\.content) == [.message(.assistant, "Cached main welcome.")])
        #expect(model.selected.modelName == "Atlas")
        #expect(model.selected.configOptions == [configOption])
        #expect(model.cachedPreview(for: "side-42") == "Looks good to ship.")
        #expect(model.lastActivityDate(for: "side-42") == syncedAt)
        #expect(model.cachedPreview(for: target.mainSessionID) == "Cached main welcome.")
    }

    @Test func displayTranscriptNeverBlanksAcrossDisconnectAndAutoReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = WorkspaceSnapshotCache(workspace: target.id, root: root)
        let firstTransport = try FixtureTransport(target: target, pace: .milliseconds(5))
        let secondTransport = try FixtureTransport(target: target, pace: .milliseconds(5))
        let firstClient = ACPClient(transport: firstTransport)
        let secondClient = ACPClient(transport: secondTransport)
        let clients = Mutex([firstClient, secondClient])

        let model = AgentChatModel(
            target: target,
            snapshotCache: cache,
            reconnectDelay: { _ in .milliseconds(20) }
        ) {
            clients.withLock { $0.removeFirst() }
        }
        model.setSceneActive(true)
        await model.warmUp()
        #expect(model.connectionPhase == .connected)
        #expect(model.selected.loaded)
        let initialEntries = model.selected.displayTranscript.entries.map(\.content)
        #expect(!initialEntries.isEmpty)

        // Drop the first connection unexpectedly.
        await firstClient.close()
        try await waitUntil { model.selected.connectionLost }
        // Display transcript must NEVER blank while disconnected/reconnecting!
        #expect(model.selected.hasDisplayHistory)
        #expect(model.selected.displayTranscript.entries.map(\.content) == initialEntries)
        #expect(model.connectionPhase.isConnectingOrReconnecting || model.connectionPhase == .offline(ACPError.disconnected.localizedDescription))

        // Auto-reconnect (0.5s backoff) should restore live connection on secondClient.
        try await waitUntil(timeout: .seconds(3)) { model.connectionPhase == .connected && model.selected.loaded }
        #expect(model.selected.displayTranscript.entries.map(\.content) == initialEntries)
        #expect(clients.withLock { $0.isEmpty })

        // Verify universal snapshot cache persisted the transcript for the next cold launch.
        #expect(cache.loadTranscript(for: target.mainSessionID) != nil)
        #expect(cache.loadShell() != nil)
    }

    @Test func foregroundWakeupProbeVsReconnectBehavior() async throws {
        let first = ProbeTestTransport(supportsList: true, behavior: .respond, mainText: "First connection")
        let second = ProbeTestTransport(supportsList: true, behavior: .respond, mainText: "Reconnected fresh")
        let clients = Mutex([ACPClient(transport: first), ACPClient(transport: second)])
        let model = AgentChatModel(
            target: target,
            foregroundProbeTimeout: .milliseconds(40)
        ) {
            clients.withLock { $0.removeFirst() }
        }

        await model.warmUp()
        #expect(model.connectionPhase == .connected)
        #expect(clients.withLock { $0.count } == 1)
        #expect(model.selected.displayTranscript.entries.map(\.content) == [.message(.assistant, "First connection")])

        // Short background (< 10s -> .probe) on healthy socket keeps existing warm client!
        await model.handleForegroundWakeup(.probe)
        #expect(model.connectionPhase == .connected)
        #expect(clients.withLock { $0.count } == 1)

        // Long background (>= 10s -> .reconnect) ALSO probes first and keeps a live SSH/Hermes socket!
        await model.handleForegroundWakeup(.reconnect)
        #expect(model.connectionPhase == .connected)
        #expect(clients.withLock { $0.count } == 1)
        #expect(model.selected.displayTranscript.entries.map(\.content) == [.message(.assistant, "First connection")])

        // Once the existing socket actually drops/hangs, foreground wakeup recycles & reconnects cleanly!
        await first.setBehavior(.hangAfterInit)
        await model.handleForegroundWakeup(.reconnect)
        #expect(model.connectionPhase == .connected)
        #expect(model.selected.loaded)
        #expect(clients.withLock { $0.isEmpty })
        #expect(model.selected.displayTranscript.entries.map(\.content) == [.message(.assistant, "Reconnected fresh")])
    }

    @Test func enqueueWhileDisconnectedTriggersConnectionAndDrainsOutbox() async throws {
        let transport = try FixtureTransport(target: target, pace: .milliseconds(5))
        let model = AgentChatModel(target: target) { ACPClient(transport: transport) }

        // Model has NOT connected yet, yet composer outbox is immediately ready!
        #expect(!model.selected.loaded)
        #expect(model.canQueueWhileConnecting(in: target.mainSessionID))
        #expect(model.enqueue("Send immediately on connect", in: target.mainSessionID))
        #expect(model.selected.queuedMessages.map(\.text) == ["Send immediately on connect"])

        // Enqueue auto-triggered connection; once loaded, the queued message drains automatically.
        try await waitUntil(timeout: .seconds(3)) {
            model.selected.loaded && model.selected.queuedMessages.isEmpty
                && model.selected.transcript.entries.contains { $0.content == .message(.user, "Send immediately on connect") }
        }
        #expect(model.connectionPhase == .connected)
    }

    @Test func openSavedChatLoadsCachedSessionWithoutBlockingOnSlowSessionList() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let sideID = "\(target.id)-sample-1"
        let cache = WorkspaceSnapshotCache(workspace: target.id, root: root)
        cache.saveTranscript(CachedChatTranscript(
            messages: [
                CachedTranscriptMessage(messageID: "cached-side", role: .assistant, text: "Cached side message")
            ]
        ), for: sideID)

        // session/list takes 5 full seconds, while session/load is instant!
        let transport = try FixtureTransport(
            target: target,
            pace: .milliseconds(5),
            catalog: ["Fast side chat"],
            catalogDelay: .seconds(5)
        )
        let model = AgentChatModel(target: target, snapshotCache: cache) { ACPClient(transport: transport) }

        let clock = ContinuousClock()
        let started = clock.now
        let opened = await model.openSavedChat(sideID)
        let elapsed = started.duration(to: clock.now)

        #expect(opened)
        #expect(model.selectedID == sideID)
        #expect(model.selected.loaded)
        #expect(model.selected.displayTranscript.entries.map(\.content) == [.message(.assistant, "Fixture chat: Fast side chat")])
        // Must complete well before the 5-second session/list finishes!
        #expect(elapsed < .seconds(2))
        model.disconnect()
    }

    @Test func recentPreviewDoesNotDuplicateCachedMessagesWithDifferentMessageIDs() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        var cached = Transcript()
        cached.apply(.message(sessionID: "s1", messageID: "live-uuid-1", role: .user, text: "Check status"))
        cached.apply(.tool(sessionID: "s1", activity: ToolActivity(id: "t-1", title: "Run tests", status: "completed")))
        cached.apply(.message(sessionID: "s1", messageID: "live-uuid-2", role: .assistant, text: "All green."))

        let cache = WorkspaceSnapshotCache(workspace: target.id, root: root)
        cache.saveTranscript(cached, for: "s1")
        var restored = cache.loadTranscript(for: "s1")!.makeTranscript()
        let beforeEntries = restored.entries

        // Simulate `_riptide/session/recent` returning integer row_ids for the same already-cached messages.
        var recent = Transcript()
        recent.apply(.message(sessionID: "s1", messageID: "101", role: .user, text: "Check status"))
        recent.apply(.message(sessionID: "s1", messageID: "102", role: .assistant, text: "All green."))
        restored.appendRecent(recent, in: "s1")

        #expect(restored.entries == beforeEntries)

        // When a genuinely new message arrives after the cached tail, only the new message is appended.
        recent.apply(.message(sessionID: "s1", messageID: "103", role: .assistant, text: "Follow-up ready."))
        restored.appendRecent(recent, in: "s1")
        #expect(restored.entries.count == beforeEntries.count + 1)
        #expect(restored.entries.last?.content == .message(.assistant, "Follow-up ready."))
    }

    @Test func serverSideCronReplyUpdatesActivityTimestampAndCompletedReplies() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let oldDate = Date(timeIntervalSince1970: 1_796_558_000) // ~20h earlier
        let newDate = Date(timeIntervalSince1970: 1_796_630_691) // fresh cron reply

        // Seed yesterday's cached transcript + shell snapshot
        let mainID = target.mainSessionID
        let cache = WorkspaceSnapshotCache(workspace: target.id, root: root)
        var oldTranscript = Transcript()
        oldTranscript.apply(.message(sessionID: mainID, messageID: "100", role: .assistant, text: "Yesterday status.", timestamp: oldDate))
        cache.saveTranscript(oldTranscript, for: mainID, savedAt: oldDate)
        cache.saveShell(WorkspaceShellSnapshot(
            sessions: [CachedSessionSummary(id: mainID, title: "Main Chat", cwd: target.cwd, lastActivityAt: oldDate, lastMessagePreview: "Yesterday status.")],
            updatedAt: oldDate
        ))

        let transport = ServerCronReplyTransport(mainSessionID: mainID, cwd: target.cwd, oldDate: oldDate, newDate: newDate)
        let model = AgentChatModel(
            target: target,
            snapshotCache: cache,
            connect: { ACPClient(transport: transport) }
        )

        // Before connecting, cache shows yesterday's timestamp
        #expect(model.lastActivityDate(for: mainID) == oldDate)

        // Warm up -> loads updated server transcript containing today's cron delivery
        await model.warmUp()
        try await waitUntil { model.isLoaded(mainID) }
        try await waitUntil { model.sessions.contains(where: { $0.id == "side-1" }) }

        // Activity timestamp advances to the fresh server timestamp (not stuck at 20h ago!)
        let updatedActivity = try #require(model.lastActivityDate(for: mainID))
        #expect(abs(updatedActivity.timeIntervalSince(newDate)) < 1)

        // Completed reply is recorded so WorkspaceState un-settles the thread & surfaces it in Needs you
        let completed = try #require(model.completedReplies[mainID])
        #expect(completed.preview == "Weekly reconciliation blocked.")
        #expect(abs(completed.date.timeIntervalSince(newDate)) < 1)

        // Side session's updatedAt from session/list is parsed and exposed
        let sideActivity = try #require(model.lastActivityDate(for: "side-1"))
        #expect(abs(sideActivity.timeIntervalSince(newDate)) < 1)

        model.disconnect()
    }

    @Test func coordinatedReconnectPendingBlocksOfflineRaceWithoutFlickeringConnectedModel() async throws {
        let transport = ProbeTestTransport(supportsList: true, behavior: .respond, mainText: "Live")
        let connectCount = Mutex(0)
        let model = AgentChatModel(target: target) {
            connectCount.withLock { $0 += 1 }
            return ACPClient(transport: transport)
        }

        // Before connecting (idle / offline), marking coordinated reconnect pending transitions
        // connectionPhase to .reconnecting immediately without opening a transport yet.
        #expect(!model.connectionPhase.isConnectingOrReconnecting)
        model.markCoordinatedReconnectPending()
        #expect(model.connectionPhase.isConnectingOrReconnecting)
        #expect(connectCount.withLock { $0 } == 0)

        // Once connected, markCoordinatedReconnectPending leaves .connected untouched (zero flicker).
        await model.warmUp()
        #expect(model.connectionPhase == .connected)
        #expect(connectCount.withLock { $0 } == 1)
        model.markCoordinatedReconnectPending()
        #expect(model.connectionPhase == .connected)
        #expect(connectCount.withLock { $0 } == 1)

        // After disconnect (simulating iOS suspending and dropping socket in background),
        // markCoordinatedReconnectPending transitions back to .reconnecting synchronously.
        model.disconnect()
        #expect(!model.connectionPhase.isConnected)
        model.markCoordinatedReconnectPending()
        #expect(model.connectionPhase.isConnectingOrReconnecting)
        #expect(connectCount.withLock { $0 } == 1)
    }

    @Test func coldOpenCoordinatedConnectPendingUsesConnectingNotReconnecting() async throws {
        let transport = ProbeTestTransport(supportsList: true, behavior: .respond, mainText: "Live")
        let model = AgentChatModel(target: target) { ACPClient(transport: transport) }

        // On cold launch (never connected yet), coordinated connect shows `.connecting`, never `.reconnecting`,
        // and still reports `needsWarmConnect` so coordinated warm-up does not skip it.
        #expect(!model.hasConnectedOnce)
        #expect(model.needsWarmConnect)
        model.markCoordinatedConnectPending()
        #expect(model.connectionPhase == .connecting)
        #expect(model.needsWarmConnect)

        await model.warmUp()
        #expect(model.connectionPhase == .connected)
        #expect(model.hasConnectedOnce)
        #expect(!model.needsWarmConnect)

        // After a real disconnect following a live connection, coordinated connect shows `.reconnecting`.
        model.disconnect()
        #expect(model.needsWarmConnect)
        model.markCoordinatedConnectPending()
        #expect(model.connectionPhase == .reconnecting(attempt: 1))
        #expect(model.needsWarmConnect)
    }

    @Test func coordinatedConnectPendingClearsOnceWarmUpStartsAndRecoversOnNetworkRestored() async throws {
        // Active in-flight connect clears `needsWarmConnect` so concurrent callers don't double-warm.
        let hangingTransport = ProbeTestTransport(supportsList: true, behavior: .hangAfterInit, mainText: "Live")
        let inFlightModel = AgentChatModel(target: target) { ACPClient(transport: hangingTransport) }
        inFlightModel.markCoordinatedConnectPending()
        #expect(inFlightModel.connectionPhase == .connecting)
        #expect(inFlightModel.needsWarmConnect)

        let warmTask = Task { await inFlightModel.warmUp() }
        try await waitUntil { !inFlightModel.needsWarmConnect }
        #expect(inFlightModel.connectionPhase == .connecting)
        #expect(!inFlightModel.needsWarmConnect)
        // Re-marking while an active connect is already running must not re-arm `needsWarmConnect`.
        inFlightModel.markCoordinatedConnectPending()
        #expect(!inFlightModel.needsWarmConnect)
        warmTask.cancel()
        inFlightModel.disconnect()

        // If a cold-open model is stranded in `.connecting` before any client started, network restore warms it.
        let transport = ProbeTestTransport(supportsList: true, behavior: .respond, mainText: "Recovered")
        let strandedModel = AgentChatModel(target: target) { ACPClient(transport: transport) }
        strandedModel.markCoordinatedConnectPending()
        #expect(strandedModel.connectionPhase == .connecting)
        #expect(strandedModel.needsWarmConnect)

        await strandedModel.handleNetworkRestored()
        #expect(strandedModel.connectionPhase == .connected)
        #expect(!strandedModel.needsWarmConnect)
    }

    @Test func workspaceConnectionStatusDoesNotBlockHeaderOnSingleDegradedSharedHostSibling() throws {
        let hostA = SSHHostKey(wsMuxURL: try #require(URL(string: "wss://vps-a.example.test/mux")))
        let hostB = SSHHostKey(wsMuxURL: try #require(URL(string: "wss://vps-b.example.test/mux")))

        // Foreground resume: while ALL agents on hostA are reconnecting, global header shows `.reconnecting`.
        #expect(
            WorkspaceConnectionStatus.aggregate(
                entries: [
                    .init(hostKey: hostA, phase: .reconnecting(attempt: 1)),
                    .init(hostKey: hostA, phase: .reconnecting(attempt: 1)),
                ],
                initialConnectGraceElapsed: true
            ) == .reconnecting
        )

        // As soon as the primary agent on hostA reconnects, slow/stuck background siblings on the same
        // shared mux host do not hold the global header pill on `.reconnecting` or `.offline`.
        #expect(
            WorkspaceConnectionStatus.aggregate(
                entries: [
                    .init(hostKey: hostA, phase: .connected),
                    .init(hostKey: hostA, phase: .reconnecting(attempt: 2)),
                    .init(hostKey: hostA, phase: .offline("The agent did not respond in time.")),
                    .init(hostKey: hostA, phase: .connecting),
                ],
                initialConnectGraceElapsed: true
            ) == .connected
        )

        // A genuinely disconnected second host or standalone agent still surfaces on the global header.
        #expect(
            WorkspaceConnectionStatus.aggregate(
                entries: [
                    .init(hostKey: hostA, phase: .connected),
                    .init(hostKey: hostB, phase: .reconnecting(attempt: 1)),
                ],
                initialConnectGraceElapsed: true
            ) == .reconnecting
        )
        #expect(
            WorkspaceConnectionStatus.aggregate(
                entries: [
                    .init(hostKey: hostA, phase: .connected),
                    .init(hostKey: nil, phase: .offline("Offline")),
                ],
                initialConnectGraceElapsed: true
            ) == .offline("Offline")
        )

        // Cold-open grace still suppresses `.connecting` briefly before any agent connects.
        #expect(
            WorkspaceConnectionStatus.aggregate(
                entries: [.init(hostKey: hostA, phase: .connecting)],
                initialConnectGraceElapsed: false
            ) == .connected
        )
        #expect(
            WorkspaceConnectionStatus.aggregate(
                entries: [.init(hostKey: hostA, phase: .connecting)],
                initialConnectGraceElapsed: true
            ) == .connecting
        )
    }

    @Test func reconnectPreservesHydratedCheckpointForUnchangedDeltaAndMidLoadPreviewFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let historyCache = ChatHistoryCache(workspace: target.id, root: root.appending(path: "history"))
        let snapshotCache = WorkspaceSnapshotCache(workspace: target.id, root: root.appending(path: "snapshots"))
        let chat = target.mainSessionID

        let cp1 = try #require(ChatHistoryCheckpoint(wire: ["rows": .integer(2), "digest": .string(String(repeating: "1", count: 64))]))
        let cp2 = try #require(ChatHistoryCheckpoint(wire: ["rows": .integer(3), "digest": .string(String(repeating: "2", count: 64))]))
        let cp3 = try #require(ChatHistoryCheckpoint(wire: ["rows": .integer(4), "digest": .string(String(repeating: "3", count: 64))]))

        let msg1: JSON = ["sessionUpdate": "user_message_chunk", "messageId": "1", "content": ["type": "text", "text": "Hello"]]
        let msg2: JSON = ["sessionUpdate": "agent_message_chunk", "messageId": "2", "content": ["type": "text", "text": "Hi there"]]
        let msg3: JSON = ["sessionUpdate": "agent_message_chunk", "messageId": "3", "content": ["type": "text", "text": "Background reply"]]
        let msg4: JSON = ["sessionUpdate": "agent_message_chunk", "messageId": "4", "content": ["type": "text", "text": "After preview reply"]]

        let t1 = FastResumeReconnectTransport(sessionID: chat, checkpoint: cp1, reuseHistory: false, delta: [msg1, msg2])
        let t2 = FastResumeReconnectTransport(sessionID: chat, checkpoint: cp1, reuseHistory: true, delta: [])
        let t3 = FastResumeReconnectTransport(sessionID: chat, checkpoint: cp2, reuseHistory: true, delta: [msg3])
        let t4 = FastResumeReconnectTransport(
            sessionID: chat,
            checkpoint: cp3,
            reuseHistory: true,
            delta: [msg4],
            holdResumeUntilPreviewSent: true,
            recentUpdates: [msg1, msg2, msg3, msg4]
        )
        let transports = Mutex<[FastResumeReconnectTransport]>([t1, t2, t3, t4])
        let model = AgentChatModel(target: target, historyCache: historyCache, snapshotCache: snapshotCache) {
            let transport = transports.withLock { $0.removeFirst() }
            return ACPClient(transport: transport, restrictedSSH: true, requestsFastResume: true)
        }
        model.setSceneActive(true)

        // 1. Initial load populates transcript + cached checkpoint C1.
        await model.warmUp()
        #expect(model.selected.loaded)
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.user, "Hello"),
            .message(.assistant, "Hi there"),
        ])
        let initialIDs = model.selected.transcript.entries.map(\.id)

        // 2. Unchanged reconnect preserves hydrated checkpoint across clearConnection() and reuses transcript directly.
        model.prepareForHostReconnect()
        #expect(model.selected.displayTranscript.entries.map(\.id) == initialIDs)
        await model.warmUp()
        #expect(model.selected.loaded)
        #expect(await t2.receivedCheckpoint == cp1.wire)
        #expect(model.selected.transcript.entries.map(\.id) == initialIDs)
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.user, "Hello"),
            .message(.assistant, "Hi there"),
        ])

        // 3. Delta reconnect appends only the new delta onto the hydrated transcript, keeping prior UUIDs intact.
        model.prepareForHostReconnect()
        await model.warmUp()
        #expect(model.selected.loaded)
        #expect(await t3.receivedCheckpoint == cp1.wire)
        #expect(model.selected.transcript.entries.count == 3)
        #expect(Array(model.selected.transcript.entries.prefix(2).map(\.id)) == initialIDs)
        #expect(model.selected.transcript.entries.last?.content == .message(.assistant, "Background reply"))
        #expect(historyCache.read(chat)?.checkpoint == cp2)
        #expect(historyCache.read(chat)?.updates.count == 3)

        // 4. Mid-load `_riptide/session/recent` preview invalidates hydratedHistoryCheckpoints while resume is in flight;
        //    markLoaded's fallback must decode full snapshot.updates so no prior messages are lost.
        model.prepareForHostReconnect()
        let reconnect4 = Task { await model.warmUp() }
        try await waitUntil(timeout: .seconds(3)) { await t4.awaitingResumeRelease }
        try await t4.sendRecentPreviewAndWait()
        try await waitUntil(timeout: .seconds(2)) { model.selected.displayTranscript.entries.count == 4 }
        try await t4.releaseResume()
        await reconnect4.value

        #expect(model.selected.loaded)
        #expect(model.selected.transcript.entries.map(\.content) == [
            .message(.user, "Hello"),
            .message(.assistant, "Hi there"),
            .message(.assistant, "Background reply"),
            .message(.assistant, "After preview reply"),
        ])
        #expect(historyCache.read(chat)?.checkpoint == cp3)
        #expect(historyCache.read(chat)?.updates.count == 4)
        model.disconnect()
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else { throw ACPError.rejected("Condition did not settle in time.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor ProbeTestTransport: ACPTransport {
    enum Behavior: Sendable {
        case respond
        case hangAfterInit
    }

    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let supportsList: Bool
    private var behavior: Behavior
    private let mainText: String

    init(supportsList: Bool, behavior: Behavior, mainText: String = "Hello from probe transport") {
        self.supportsList = supportsList
        self.behavior = behavior
        self.mainText = mainText
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    func setBehavior(_ behavior: Behavior) {
        self.behavior = behavior
    }

    func close() async {
        output.finish()
    }

    func send(_ message: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: message)
        guard let id = request["id"], let method = request["method"]?.string else { return }
        if method == "initialize" {
            var capabilities: [String: JSON] = ["loadSession": .boolean(true)]
            if supportsList {
                capabilities["sessionCapabilities"] = ["list": [:]]
            }
            try emit(.reply(id, result: ["protocolVersion": .integer(1), "agentCapabilities": .object(capabilities)]))
            return
        }
        if behavior == .hangAfterInit {
            return
        }
        switch method {
        case "session/list":
            try emit(.reply(id, result: ["sessions": .array([])]))
        case "session/load":
            let sessionID = request["params"]?["sessionId"]?.string ?? ""
            try emit(.notification("session/update", params: [
                "sessionId": .string(sessionID),
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "m-1",
                    "content": ["type": "text", "text": .string(mainText)]
                ]
            ]))
            try emit(.reply(id, result: [:]))
        default:
            try emit(.failure(id, code: -32601, message: "Method not found"))
        }
    }

    private func emit(_ packet: JSON) throws {
        output.yield(try JSONEncoder().encode(packet))
    }
}

private actor ServerCronReplyTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let mainSessionID: String
    private let cwd: String
    private let oldDate: Date
    private let newDate: Date

    init(mainSessionID: String, cwd: String, oldDate: Date, newDate: Date) {
        self.mainSessionID = mainSessionID
        self.cwd = cwd
        self.oldDate = oldDate
        self.newDate = newDate
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    func close() async { output.finish() }

    func send(_ message: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: message)
        guard let id = request["id"], let method = request["method"]?.string else { return }
        switch method {
        case "initialize":
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "sessionCapabilities": ["list": [:]],
                ],
            ]))
        case "session/list":
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            try emit(.reply(id, result: [
                "sessions": .array([
                    ["sessionId": .string(mainSessionID), "title": .string("Main Chat"), "cwd": .string(cwd), "updatedAt": .string(iso.string(from: newDate))],
                    ["sessionId": .string("side-1"), "title": .string("Cron Side"), "cwd": .string(cwd), "updatedAt": .string(iso.string(from: newDate))],
                ]),
            ]))
        case "session/load":
            try emit(.notification("session/update", params: [
                "sessionId": .string(mainSessionID),
                "update": [
                    "sessionUpdate": .string("agent_message_chunk"),
                    "messageId": .string("100"),
                    "content": ["type": .string("text"), "text": .string("Yesterday status.")],
                    "_meta": ["app.riptide.messageTimestamp": .number(oldDate.timeIntervalSince1970)],
                ],
            ]))
            try emit(.notification("session/update", params: [
                "sessionId": .string(mainSessionID),
                "update": [
                    "sessionUpdate": .string("agent_message_chunk"),
                    "messageId": .string("200"),
                    "content": ["type": .string("text"), "text": .string("Weekly reconciliation blocked.")],
                    "_meta": ["app.riptide.messageTimestamp": .number(newDate.timeIntervalSince1970)],
                ],
            ]))
            try emit(.reply(id, result: [:]))
        default:
            try emit(.reply(id, result: [:]))
        }
    }

    private func emit(_ value: JSON) throws {
        output.yield(try JSONEncoder().encode(value))
    }
}

private actor FastResumeReconnectTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let sessionID: String
    private let checkpoint: ChatHistoryCheckpoint
    private let reuseHistory: Bool
    private let delta: [JSON]
    private let holdResumeUntilPreviewSent: Bool
    private let recentUpdates: [JSON]
    private var resumeID: JSON?
    private var recentID: JSON?
    var receivedCheckpoint: JSON?

    init(
        sessionID: String,
        checkpoint: ChatHistoryCheckpoint,
        reuseHistory: Bool,
        delta: [JSON],
        holdResumeUntilPreviewSent: Bool = false,
        recentUpdates: [JSON] = []
    ) {
        self.sessionID = sessionID
        self.checkpoint = checkpoint
        self.reuseHistory = reuseHistory
        self.delta = delta
        self.holdResumeUntilPreviewSent = holdResumeUntilPreviewSent
        self.recentUpdates = recentUpdates
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    var awaitingResumeRelease: Bool {
        resumeID != nil && recentID != nil
    }

    func close() async { output.finish() }

    func send(_ message: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: message)
        guard let id = request["id"], let method = request["method"]?.string else { return }
        switch method {
        case "initialize":
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "sessionCapabilities": ["list": [:]],
                    "_meta": ["app.riptide.fastResume": .integer(1)],
                ],
            ]))
        case "_riptide/session/resume":
            receivedCheckpoint = request["params"]?["checkpoint"]
            resumeID = id
            if !holdResumeUntilPreviewSent {
                try releaseResume()
            }
        case "_riptide/session/recent":
            recentID = id
        case "session/list":
            try emit(.reply(id, result: ["sessions": .array([])]))
        default:
            try emit(.reply(id, result: [:]))
        }
    }

    func sendRecentPreviewAndWait() throws {
        guard let recentID else { return }
        self.recentID = nil
        try emit(.reply(recentID, result: ["updates": .array(recentUpdates)]))
    }

    func releaseResume() throws {
        guard let resumeID else { return }
        self.resumeID = nil
        for update in delta {
            try emit(.notification("_riptide/session/history", params: [
                "sessionId": .string(sessionID),
                "update": update,
            ]))
        }
        try emit(.reply(resumeID, result: [
            "checkpoint": checkpoint.wire,
            "reuseHistory": .boolean(reuseHistory),
            "configOptions": .array([]),
        ]))
    }

    private func emit(_ value: JSON) throws {
        output.yield(try JSONEncoder().encode(value))
    }
}

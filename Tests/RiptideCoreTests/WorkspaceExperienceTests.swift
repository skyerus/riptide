import Foundation
import Testing
@testable import RiptideCore

struct WorkspaceExperienceTests {
    @Test func growingAReplyDoesNotOverrideTheReadersScrollIntent() {
        var follow = TranscriptFollow()
        follow.geometryChanged(nearBottom: false)
        #expect(follow.canScrollAutomatically)
        follow.phaseChanged(.scrolling, nearBottom: true)
        #expect(!follow.canScrollAutomatically)
        follow.geometryChanged(nearBottom: false)
        follow.phaseChanged(.idle, nearBottom: false)
        #expect(!follow.following)
        follow.geometryChanged(nearBottom: true)
        #expect(!follow.following)
        follow.jumpToLatest()
        #expect(follow.canScrollAutomatically)
    }

    @Test func holdingTheTranscriptPausesUntilReleaseWithoutChangingReadingIntent() {
        var live = TranscriptFollow()
        live.phaseChanged(.touching, nearBottom: true)
        #expect(!live.canScrollAutomatically)
        live.geometryChanged(nearBottom: false)
        live.phaseChanged(.idle, nearBottom: false)
        #expect(live.canScrollAutomatically)

        var reading = TranscriptFollow(following: false)
        reading.phaseChanged(.touching, nearBottom: false)
        reading.phaseChanged(.idle, nearBottom: false)
        #expect(!reading.canScrollAutomatically)
        reading.phaseChanged(.scrolling, nearBottom: true)
        #expect(!reading.canScrollAutomatically)
        reading.phaseChanged(.idle, nearBottom: true)
        #expect(reading.canScrollAutomatically)
    }

    @Test func scrollMetricsDetectsOvershootShrinkAndUnmaterializedBottom() {
        let settled = TranscriptScrollMetrics(contentHeight: 4_000, containerHeight: 800, contentOffsetY: 3_084, topInset: 116)
        #expect(settled.latestOffset == 3_200)
        #expect(settled.atLatest)
        #expect(!settled.overshot)
        #expect(!settled.needsBottomSync(after: settled, bottomSentinelVisible: true))
        #expect(settled.needsBottomSync(after: settled, bottomSentinelVisible: false))

        let overshot = TranscriptScrollMetrics(contentHeight: 2_500, containerHeight: 800, contentOffsetY: 3_084, topInset: 116)
        #expect(overshot.atLatest)
        #expect(overshot.overshot)
        #expect(overshot.needsBottomSync(after: settled, bottomSentinelVisible: true))

        let clampedShrink = TranscriptScrollMetrics(contentHeight: 2_500, containerHeight: 800, contentOffsetY: 1_584, topInset: 116)
        #expect(clampedShrink.atLatest)
        #expect(!clampedShrink.overshot)
        #expect(clampedShrink.needsBottomSync(after: settled, bottomSentinelVisible: true))

        let shortChat = TranscriptScrollMetrics(contentHeight: 300, containerHeight: 800, contentOffsetY: -116, topInset: 116)
        #expect(shortChat.latestOffset == 0)
        #expect(shortChat.atLatest)
        #expect(!shortChat.overshot)
        #expect(!shortChat.needsBottomSync(after: shortChat, bottomSentinelVisible: false))
    }

    @Test func searchCanCombineWorkspaceAndChatTermsAndPrefersExactNumbers() throws {
        let search = WorkspaceSearch("OPS 12 café incident 23")
        let exact = try #require(search.score(title: "Café Incident 23 Review", context: "Ops 12"))
        let prefix = try #require(search.score(title: "Cafe Incident 230 Review", context: "Ops 120"))
        #expect(exact > prefix)
        #expect(search.score(title: "Café Incident 23 Review", context: "Ops 1") == nil)
        #expect(search.score(title: "Café Incident 2 Review", context: "Ops 12") == nil)
    }

    @Test func attentionDoesNotCrossWorkspacesAndApprovalsComeFirst() {
        let first = WorkspaceChatID(workspace: "first", chat: "shared-id")
        let second = WorkspaceChatID(workspace: "second", chat: "shared-id")
        let sample = Date(timeIntervalSince1970: 100)
        let reply = WorkspaceAttention(chat: first, title: "First", reason: .reply, date: sample)
        let approval = WorkspaceAttention(chat: second, title: "Second", reason: .approval, date: sample)
        let saved = WorkspaceAttention(chat: first, title: "First", reason: .followUp, date: sample.addingTimeInterval(100))
        #expect(Set([reply.id, approval.id, saved.id]).count == 3)
        #expect(WorkspaceAttention.prioritized([reply, saved, approval]).map(\.reason) == [.approval, .reply, .followUp])
        #expect(WorkspaceAttention.onePerChat([saved, reply, approval]) == [approval, reply])
    }

    @Test func desktopPresenceOnlyHoldsAlertsWhileItIsFreshAndActive() {
        let now = Date(timeIntervalSince1970: 1000)
        let policy = AttentionPolicy(delivery: .whenAway)
        #expect(!policy.allows(.approval, appIsActive: false, desktop: DesktopPresence(active: true, observedAt: 980), now: now))
        #expect(policy.allows(.approval, appIsActive: false, desktop: DesktopPresence(active: true, observedAt: 900), now: now))
        #expect(policy.allows(.approval, appIsActive: false, desktop: DesktopPresence(active: false, observedAt: 999), now: now))
        #expect(policy.allows(.reply, appIsActive: false, desktop: nil, now: now))
        #expect(!policy.allows(.reply, appIsActive: true, desktop: nil, now: now))
        #expect(!policy.allows(.followUp, appIsActive: false, desktop: nil, now: now))
        #expect(!AttentionPolicy(delivery: .off).allows(.approval, appIsActive: false, desktop: nil, now: now))
        #expect(!AttentionPolicy(delivery: .always, replies: false).allows(.reply, appIsActive: false, desktop: nil, now: now))
    }

    @Test func notificationsUseOnlyTheFirstNonemptyReplyLine() throws {
        let chat = WorkspaceChatID(workspace: "agent", chat: "main")
        let entry = WorkspaceAttention(chat: chat, title: "Main Chat", reason: .reply,
                                       replyText: "\r\n  Your update is ready. \r\nThe rest of the reply.")
        #expect(entry.notificationBody == "Your update is ready.")
        let restored = try JSONDecoder().decode(WorkspaceAttention.self, from: JSONEncoder().encode(entry))
        #expect(restored.id == entry.id)
        #expect(restored.notificationBody == "Reply ready")
        #expect(WorkspaceAttention(chat: chat, title: "Main Chat", reason: .reply, replyText: " \n\t").notificationBody == "Reply ready")
        #expect(WorkspaceAttention(chat: chat, title: "Main Chat", reason: .approval, replyText: "Tool details").notificationBody == "Approval needed")
        #expect(WorkspaceAttention.preview(String(repeating: "🙂", count: 200)) == String(repeating: "🙂", count: 179) + "…")
        #expect(WorkspaceAttention.preview("**Done and verified on `hello@example.com`.**") == "Done and verified on hello@example.com.")
        #expect(WorkspaceAttention.preview("## Status [PR #42](https://github.com/org/repo/pull/42) merged") == "Status PR #42 merged")
    }

    @Test func codexReplyPreviewUsesTheFinalAnswerWhenPresent() {
        var turn = CodexTranscriptTurn(id: "turn")
        turn.upsert(.init(id: "progress", role: .assistant, text: "Checking.", streaming: false, phase: .commentary))
        #expect(turn.replyText == nil)
        turn.upsert(.init(id: "partial", role: .assistant, text: "An interim answer.", streaming: false, phase: .partialAnswer))
        #expect(turn.replyText == "An interim answer.")
        turn.upsert(.init(id: "final", role: .assistant, text: "The final answer.", streaming: false, phase: .finalAnswer))
        #expect(turn.replyText == "The final answer.")
        #expect(turn.visibleMessages(isActive: true).map(\.id) == ["progress", "partial", "final"])
        #expect(turn.visibleMessages(isActive: false).map(\.id) == ["partial", "final"])
    }

    @Test func codexCompactionKeepsItsPlaceAndDoesNotBecomeAReply() throws {
        let item: JSON = ["type": "contextCompaction", "id": "compact", "startedAtMs": .integer(1_000)]
        let start = try #require(ContextCompaction(item, running: true))
        let completion: JSON = [
            "type": "contextCompaction", "id": "compact", "startedAtMs": .integer(1_000), "completedAtMs": .integer(8_000)
        ]
        let end = try #require(ContextCompaction(completion, running: false))
        let replay = try #require(ContextCompaction(historicalItem: completion, turnInProgress: false))
        #expect(replay.state == .completed(elapsed: nil))
        #expect(ContextCompaction(historicalItem: item, turnInProgress: false) == nil)

        var turn = CodexTranscriptTurn(id: "turn")
        turn.upsert(.init(id: "prompt", role: .user, text: "Review this", streaming: false))
        turn.upsert(start)
        #expect(turn.isCompactingContext)
        #expect(turn.replyText == nil)
        #expect(turn.visibleEntries(isActive: false).map(\.id) == [.message("prompt")])

        turn.upsert(.init(id: "reply", role: .assistant, text: "Ready.", streaming: false))
        turn.upsert(end)
        turn.upsert(replay)
        turn.upsert(start)
        #expect(!turn.isCompactingContext)
        #expect(turn.visibleEntries(isActive: false).map(\.id) == [.message("prompt"), .contextCompaction("compact"), .message("reply")])
        guard case .contextCompaction(let compaction) = turn.entries[1] else {
            Issue.record("Expected the compaction between the prompt and reply.")
            return
        }
        #expect(compaction.state == .completed(elapsed: 7))
        #expect(turn.replyText == "Ready.")
    }

    @Test func legacyCompactionOnlyRecognizesTheCompleteProtocolRecord() {
        let record = #"[codex contextCompaction] {"type":"contextCompaction","id":"existing","startedAtMs":1000,"completedAtMs":8000}"#
        #expect(ContextCompaction(legacyRecord: record)?.state == .completed(elapsed: nil))
        #expect(ContextCompaction(legacyRecord: "Example: " + record) == nil)
        #expect(ContextCompaction(legacyRecord: record + "\nThis is a reply.") == nil)
        #expect(ContextCompaction(legacyRecord: #"[codex contextCompaction] {"type":"agentMessage","id":"existing"}"#) == nil)
    }

    @Test func appServerStatusDistinguishesInputApprovalAndUnloaded() throws {
        let approval = try #require(CodexChatSummary(["id": "chat", "status": [
            "type": "active", "activeFlags": .array(["waitingOnApproval"])
        ]]))
        #expect(approval.status == .approval)
        let input = try #require(CodexChatSummary(["id": "chat", "status": [
            "type": "active", "activeFlags": .array(["waitingOnUserInput"])
        ]]))
        #expect(input.status == .input)
        let unloaded = try #require(CodexChatSummary(["id": "chat", "status": ["type": "notLoaded"]]))
        #expect(unloaded.status == .unknown)
    }

    @Test func liveTurnUsesStableItemIdentityAndNeverReadsRawReasoning() throws {
        let initial = try #require(CodexWorkDecoder.decode("item/started", ["item": [
            "id": "cmd1", "type": "commandExecution", "command": "swift test", "status": "inProgress"
        ]]))
        let output = try #require(CodexWorkDecoder.decode("item/commandExecution/outputDelta", [
            "itemId": "cmd1", "delta": "Compiling module"
        ]))
        let final = try #require(CodexWorkDecoder.decode("item/completed", ["item": [
            "id": "cmd1", "type": "commandExecution", "command": "swift test", "status": "completed",
            "aggregatedOutput": "Build finished"
        ]]))
        var progress = CodexTurnProgress()
        progress.apply(initial)
        progress.apply(output)
        #expect(progress.current?.detail == "Compiling module")
        progress.apply(final)
        #expect(progress.current == nil)
        #expect(progress.items.map(\.detail) == ["Build finished"])
        #expect(CodexWorkDecoder.decode("item/reasoning/textDelta", ["itemId": "summary", "delta": "not displayable"]) == nil)
        let summary = try #require(CodexWorkDecoder.decode("item/completed", ["item": [
            "id": "summary", "type": "reasoning", "summary": .array(["Reviewed inputs"]),
            "content": .array(["not displayable"])
        ]]))
        progress.apply(summary)
        #expect(progress.items.last?.detail == "Reviewed inputs")
    }

    @Test func liveTurnKeepsEarlierCallsInTheActivityList() throws {
        var progress = CodexTurnProgress()
        for index in 0..<40 {
            let update = try #require(CodexWorkDecoder.decode("item/completed", ["item": [
                "id": .string("tool-\(index)"), "type": "commandExecution", "command": "List files"
            ]]))
            progress.apply(update)
        }
        let current = try #require(CodexWorkDecoder.decode("item/started", ["item": [
            "id": "agent", "type": "collabAgentToolCall", "tool": "wait", "status": "inProgress"
        ]]))
        progress.apply(current)
        #expect(progress.items.count == 41)
        #expect(progress.items.first?.id == "tool-0")
        #expect(progress.current?.id == "agent")
    }

    @Test func relayRequiresTLSAndKeepsPairingSecretInTheAuthorizationHeader() async throws {
        let token = String(repeating: "t", count: 40)
        #expect(AttentionRelay(origin: "http://host.example", bearer: token) == nil)
        #expect(AttentionRelay(origin: "https://host.example/?token=one", bearer: token) == nil)
        let request: @Sendable (URLRequest) async throws -> Data = { request in
            #expect(request.url?.absoluteString == "https://relay.example:9443/v1/presence")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
            #expect(request.httpMethod == "GET")
            return Data(#"{"active":true,"observedAt":9876}"#.utf8)
        }
        let relay = try #require(AttentionRelay(origin: "https://relay.example:9443", bearer: token, request: request))
        #expect(try await relay.presence() == DesktopPresence(active: true, observedAt: 9876))
    }

    @Test func relayRequestsThePresenceOfOnlyTheAttentionEventsWorkspace() async throws {
        let request: @Sendable (URLRequest) async throws -> Data = { request in
            #expect(request.url?.absoluteString == "https://relay.example/v1/presence?workspace=work-codex")
            return Data("null".utf8)
        }
        let relay = try #require(AttentionRelay(origin: "https://relay.example", bearer: String(repeating: "t", count: 40), request: request))
        #expect(try await relay.presence(workspace: "work-codex") == nil)
    }

    @Test(arguments: [true, false])
    func relaySendsCallMuteForOneDeviceAndChat(active: Bool) async throws {
        let device = UUID()
        let call = UUID()
        let chat = WorkspaceChatID(workspace: "hermes", chat: "main")
        let request: @Sendable (URLRequest) async throws -> Data = { request in
            #expect(request.url?.path == "/v1/call-reply-mute")
            #expect(request.httpMethod == "POST")
            let body = try JSONDecoder().decode(JSON.self, from: #require(request.httpBody))
            #expect(body == [
                "id": .string(device.uuidString), "call": .string(call.uuidString),
                "workspace": .string(chat.workspace), "chat": .string(chat.chat), "active": .boolean(active)
            ])
            return Data(#"{"ok":true}"#.utf8)
        }
        let relay = try #require(AttentionRelay(origin: "https://relay.example",
                                                 bearer: String(repeating: "t", count: 40), request: request))
        try await relay.setCallReplyMute(device: device, call: call, chat: chat, active: active)
    }
}

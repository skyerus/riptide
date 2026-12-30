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

    @Test func legacyCompactionOnlyRecognizesTheCompleteProtocolRecord() {
        let record = #"[codex contextCompaction] {"type":"contextCompaction","id":"existing","startedAtMs":1000,"completedAtMs":8000}"#
        #expect(ContextCompaction(legacyRecord: record)?.state == .completed(elapsed: nil))
        #expect(ContextCompaction(legacyRecord: "Example: " + record) == nil)
        #expect(ContextCompaction(legacyRecord: record + "\nThis is a reply.") == nil)
        #expect(ContextCompaction(legacyRecord: #"[codex contextCompaction] {"type":"agentMessage","id":"existing"}"#) == nil)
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

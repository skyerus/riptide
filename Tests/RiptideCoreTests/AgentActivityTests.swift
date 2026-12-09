import Foundation
import RiptideCore
import Testing

@Suite("Agent Activity & Live Activity")
struct AgentActivityTests {
    @Test("Aggregates active rows in T3 Code priority order with recent terminal fill")
    func aggregatePriorityAndCap() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let inputs: [AgentActivityInput] = [
            .init(chat: .init(workspace: "w1", chat: "c1"), agentName: "Codex", threadTitle: "Running task", phase: .running, updatedAt: now),
            .init(chat: .init(workspace: "w2", chat: "c2"), agentName: "Hermes", threadTitle: "Needs approval", phase: .waitingForApproval, updatedAt: now.addingTimeInterval(-30)),
            .init(chat: .init(workspace: "w3", chat: "c3"), agentName: "OpenClaw", threadTitle: "Needs input", phase: .waitingForInput, updatedAt: now.addingTimeInterval(-10)),
            .init(chat: .init(workspace: "w4", chat: "c4"), agentName: "Devin", threadTitle: "Done recently", phase: .completed, updatedAt: now.addingTimeInterval(-60)),
            .init(chat: .init(workspace: "w5", chat: "c5"), agentName: "Hermes", threadTitle: "Done long ago", phase: .completed, updatedAt: now.addingTimeInterval(-30 * 60)),
        ]

        let payload = try #require(AgentActivityAggregator.makePayload(states: inputs, now: now))
        #expect(payload.activeCount == 3)
        #expect(payload.subtitle == "Agent work in progress")
        let rows = try #require(payload.activities)
        #expect(rows.count == 4)
        // Input & Approval come first (priority 0, newer first), then running (priority 2), then recent completed (within 15m).
        #expect(rows[0].phase == "waiting_for_input")
        #expect(rows[0].status == "Input")
        #expect(rows[1].phase == "waiting_for_approval")
        #expect(rows[1].status == "Approval")
        #expect(rows[2].phase == "running")
        #expect(rows[2].status == "Working")
        #expect(rows[3].phase == "completed")
        #expect(rows[3].status == "Done")
    }

    @Test("Produces terminal summary when no active rows remain")
    func terminalSummaryWhenAllDone() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let failed = AgentActivityInput(
            chat: .init(workspace: "hermes", chat: "main"),
            agentName: "Hermes",
            threadTitle: "Deploy staging",
            phase: .failed,
            updatedAt: now
        )
        let payload = try #require(AgentActivityAggregator.makePayload(states: [], terminalState: failed, now: now))
        #expect(payload.activeCount == 0)
        #expect(payload.subtitle == "Agent work failed")
        #expect(payload.activities?.count == 1)
        #expect(payload.activities?.first?.status == "Failed")
    }

    @Test("Caps displayed rows at five and truncates long text")
    func rowCapAndTruncation() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let longTitle = String(repeating: "a", count: 200)
        let inputs = (1...7).map { index in
            AgentActivityInput(
                chat: .init(workspace: "w\(index)", chat: "c\(index)"),
                agentName: "Agent \(index)",
                threadTitle: longTitle,
                phase: .running,
                updatedAt: now.addingTimeInterval(Double(-index))
            )
        }
        let payload = try #require(AgentActivityAggregator.makePayload(states: inputs, now: now))
        #expect(payload.activeCount == 7)
        #expect(payload.activities?.count == 5)
        #expect(payload.activities?.first?.threadTitle.count == AgentActivityConstants.maxSummaryTextLength)
        #expect(payload.activities?.first?.threadTitle.hasSuffix("...") == true)
    }

    @Test("Round-trips Live Activity deep links safely")
    func deepLinkRoundTrip() throws {
        let path = AgentActivityDeepLink.path(workspace: "hermes-vps", chat: "session:42/main")
        let url = try #require(AgentActivityDeepLink.url(from: path))
        #expect(url.scheme == "riptide")
        let parsed = try #require(AgentActivityDeepLink.parse(url))
        #expect(parsed == WorkspaceChatID(workspace: "hermes-vps", chat: "session:42/main"))
        // Reject protocol-relative paths.
        #expect(AgentActivityDeepLink.url(from: "//evil.example/phish") == nil)
        #expect(AgentActivityDeepLink.sanitizePath("//evil.example") == "/")
    }

    @Test("AttentionPolicy decodes legacy JSON without liveActivities field as enabled")
    func attentionPolicyBackwardCompatibility() throws {
        let legacyJSON = #"{"delivery":"whenAway","approvals":true,"replies":false}"#
        let policy = try JSONDecoder().decode(AttentionPolicy.self, from: Data(legacyJSON.utf8))
        #expect(policy.delivery == .whenAway)
        #expect(policy.approvals == true)
        #expect(policy.replies == false)
        #expect(policy.liveActivities == true)
    }

    @Test("Payload encodes and decodes cleanly for ActivityKit ContentState props")
    func payloadJSONRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let input = AgentActivityInput(
            chat: .init(workspace: "hermes", chat: "main"),
            agentName: "Hermes",
            threadTitle: "Main Chat",
            phase: .waitingForApproval,
            updatedAt: now
        )
        let payload = try #require(AgentActivityAggregator.makePayload(states: [input], now: now))
        let json = try #require(payload.encodedJSONString())
        let decoded = try #require(AgentActivityPayload.decode(from: json))
        #expect(decoded == payload)
    }
}

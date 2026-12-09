import Foundation
@testable import RiptideCore
import Testing

@Suite struct FollowUpDeliveryTests {
    @Test func policyResolvesIdleSendRegardlessOfAlwaysSteer() {
        #expect(FollowUpPolicy.resolve(working: false, canSteer: false, alwaysSteer: false) == .init(primary: .send, alternate: nil))
        #expect(FollowUpPolicy.resolve(working: false, canSteer: true, alwaysSteer: false) == .init(primary: .send, alternate: nil))
        #expect(FollowUpPolicy.resolve(working: false, canSteer: false, alwaysSteer: true) == .init(primary: .send, alternate: nil))
        #expect(FollowUpPolicy.resolve(working: false, canSteer: true, alwaysSteer: true, preferQueueByDefault: true) == .init(primary: .send, alternate: nil))
    }

    @Test func policyPreservesDefaultSteerAndQueueOptionsWhenAlwaysSteerIsOff() {
        let acpSteerable = FollowUpPolicy.resolve(working: true, canSteer: true, alwaysSteer: false)
        #expect(acpSteerable == .init(primary: .steer, alternate: .queue))
        #expect(acpSteerable.primary.submission == .steer)

        let acpUnsteerable = FollowUpPolicy.resolve(working: true, canSteer: false, alwaysSteer: false)
        #expect(acpUnsteerable == .init(primary: .queue, alternate: nil))
        #expect(acpUnsteerable.primary.submission == .queue)

        let codexQueueDefault = FollowUpPolicy.resolve(working: true, canSteer: true, alwaysSteer: false, preferQueueByDefault: true)
        #expect(codexQueueDefault == .init(primary: .queue, alternate: .steer))
        #expect(codexQueueDefault.primary.submission == .queue)
    }

    @Test func policyTurnsOffQueueAndAlwaysSteersWhenEnabled() {
        let acpSteerable = FollowUpPolicy.resolve(working: true, canSteer: true, alwaysSteer: true)
        #expect(acpSteerable == .init(primary: .steer, alternate: nil))
        #expect(acpSteerable.primary.submission == .steer)

        let codexQueueDefaultOverridden = FollowUpPolicy.resolve(
            working: true,
            canSteer: true,
            alwaysSteer: true,
            preferQueueByDefault: true
        )
        #expect(codexQueueDefaultOverridden == .init(primary: .steer, alternate: nil))
        #expect(codexQueueDefaultOverridden.primary.submission == .steer)

        let unsteerable = FollowUpPolicy.resolve(working: true, canSteer: false, alwaysSteer: true)
        #expect(unsteerable == .init(primary: .steerUnavailable, alternate: nil))
        #expect(unsteerable.primary.submission == .steer)
    }

    @MainActor
    @Test func alwaysSteerNeverFallsBackToQueueOrSuggestsQueueOnFailure() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(sessionID: target.mainSessionID, supportsSteering: false)
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        model.alwaysSteer = true
        await model.showMain()

        #expect(model.selected.working)
        #expect(!model.selected.canSteer)
        #expect(!(await model.steer("Redirect this turn", in: target.mainSessionID)))
        #expect(model.selected.queuedMessages.isEmpty)
        #expect(model.selected.steeringError == "This reply can’t be steered right now.")
    }

    @MainActor
    @Test func alwaysSteerDoesNotEnqueueConfirmedUndeliveredFollowUp() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(sessionID: target.mainSessionID, supportsSteering: true, rejectsWithNotDelivered: true)
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        model.alwaysSteer = true
        await model.showMain()

        #expect(model.selected.working)
        #expect(model.selected.canSteer)
        #expect(!(await model.steer("Check the integration", in: target.mainSessionID)))
        #expect(model.selected.queuedMessages.isEmpty)
        #expect(model.selected.steeringError == "That reply ended before it could be steered. Your draft is still here.")
    }

    @MainActor
    @Test func alwaysSteerSteersOfflineComposedTextImmediatelyWhenReconnectingIntoActiveTurn() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(sessionID: target.mainSessionID, supportsSteering: true)
        let model = AgentChatModel(target: target) { ACPClient(transport: transport) }
        model.alwaysSteer = true

        #expect(model.canQueueWhileConnecting(in: target.mainSessionID))
        #expect(model.enqueue("Switch to plan B", in: target.mainSessionID))
        try await waitUntil {
            await transport.steers == ["Switch to plan B"] && model.selected.queuedMessages.isEmpty
        }
        #expect(model.selected.queuedMessages.isEmpty)
        #expect(model.selected.transcript.entries.contains { $0.content == .message(.user, "Switch to plan B") })
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private actor AlwaysSteerTestTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let sessionID: String
    private let supportsSteering: Bool
    private let rejectsWithNotDelivered: Bool
    private(set) var steers: [String] = []

    init(sessionID: String, supportsSteering: Bool, rejectsWithNotDelivered: Bool = false) {
        self.sessionID = sessionID
        self.supportsSteering = supportsSteering
        self.rejectsWithNotDelivered = rejectsWithNotDelivered
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    deinit { output.finish() }

    func send(_ message: Data) async throws {
        let packet = try JSONDecoder().decode(JSON.self, from: message)
        guard let method = packet["method"]?.string, let id = packet["id"] else { return }
        switch method {
        case "initialize":
            var meta: [String: JSON] = [:]
            if supportsSteering { meta["riptide.app/steering"] = .integer(1) }
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": ["loadSession": .boolean(true), "_meta": .object(meta)]
            ]))
        case "session/load":
            try emit(.notification("session/update", params: [
                "sessionId": .string(sessionID),
                "update": ["sessionUpdate": "user_message_chunk", "messageId": "initial",
                           "content": ["type": "text", "text": "Start work"]]
            ]))
            var meta: [String: JSON] = ["app.riptide.turnWorking": .boolean(true)]
            if supportsSteering { meta["app.riptide.steerAdmissionId"] = "active-reply" }
            try emit(.notification("session/update", params: [
                "sessionId": .string(sessionID),
                "update": ["sessionUpdate": "session_info_update", "_meta": .object(meta)]
            ]))
            try emit(.reply(id, result: [:]))
        case "_riptide/session/steer":
            if supportsSteering, !rejectsWithNotDelivered,
               let text = packet["params"]?["text"]?.string {
                steers.append(text)
                try emit(.reply(id, result: ["status": "steered"]))
            } else {
                try emit(.reply(id, result: ["status": "idle", "delivered": .boolean(false)]))
            }
        default:
            break
        }
    }

    private func emit(_ packet: JSON) throws {
        output.yield(try JSONEncoder().encode(packet))
    }
}

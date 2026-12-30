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
    @Test func steerWithImageAttachmentSendsPromptBlocksAndDisplaysPhoto() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(
            sessionID: target.mainSessionID,
            supportsSteering: true,
            supportsSteeringAttachments: true,
            acceptsImages: true
        )
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        model.alwaysSteer = true
        await model.showMain()

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let photo = ChatAttachment(name: "Pasted photo.jpg", data: jpeg, imageMIMEType: "image/jpeg")

        #expect(model.selected.working)
        #expect(model.selected.canSteer(attachments: [photo]))
        #expect(await model.steer("", attachments: [photo], in: target.mainSessionID))
        let steeredPrompts = await transport.steerPrompts
        #expect(steeredPrompts.count == 1)
        let blocks = steeredPrompts[0]
        #expect(blocks.contains { $0["type"] == "image" && $0["mimeType"] == "image/jpeg" && $0["data"] == .string(jpeg.base64EncodedString()) })
        #expect(blocks.contains { ($0["text"]?.string ?? "").contains(ACPClient.photoReferencePrefix) })
        let steeredEntry = model.selected.transcript.entries.last
        #expect(steeredEntry?.photos.count == 1)
        #expect(steeredEntry?.photos.first?.name == "Pasted photo.jpg")
        #expect(model.selected.steeringError == nil)
    }

    @MainActor
    @Test func steerWithFileAttachmentStagesAndSendsEvenWithoutImageSteerCapability() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(
            sessionID: target.mainSessionID,
            supportsSteering: true,
            supportsSteeringAttachments: false,
            acceptsImages: true,
            stagesAttachments: true
        )
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        model.alwaysSteer = true
        await model.showMain()

        let pdf = ChatAttachment(name: "invoice.pdf", data: Data("%PDF-1.4".utf8))
        #expect(model.selected.canSteer(attachments: [pdf]))
        #expect(await model.steer("Check this invoice", attachments: [pdf], in: target.mainSessionID))
        let steers = await transport.steers
        #expect(steers.count == 1)
        #expect(steers[0].contains("Check this invoice"))
        #expect(steers[0].contains("Host path: /staged/invoice.pdf"))
        #expect(model.selected.steeringError == nil)
    }

    @MainActor
    @Test func steerWithImageAttachmentRefusesCleanlyWhenHostLacksCapability() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(
            sessionID: target.mainSessionID,
            supportsSteering: true,
            supportsSteeringAttachments: false,
            acceptsImages: true
        )
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        model.alwaysSteer = true
        await model.showMain()

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let photo = ChatAttachment(name: "Pasted photo.jpg", data: jpeg, imageMIMEType: "image/jpeg")

        #expect(!model.selected.canSteer(attachments: [photo]))
        #expect(!(await model.steer("", attachments: [photo], in: target.mainSessionID)))
        #expect(model.selected.queuedMessages.isEmpty)
        #expect(model.selected.steeringError == "This host can’t steer image attachments while a reply is running.")
    }

    @MainActor
    @Test func alwaysSteerSteersOfflineImageAttachmentOnReconnect() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(
            sessionID: target.mainSessionID,
            supportsSteering: true,
            supportsSteeringAttachments: true,
            acceptsImages: true
        )
        let model = AgentChatModel(target: target) { ACPClient(transport: transport) }
        model.alwaysSteer = true

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let photo = ChatAttachment(name: "offline.jpg", data: jpeg, imageMIMEType: "image/jpeg")
        #expect(model.enqueue("Use this photo", attachments: [photo], in: target.mainSessionID))
        try await waitUntil {
            await transport.steerPrompts.count == 1 && model.selected.queuedMessages.isEmpty
        }
        #expect(model.selected.transcript.entries.last?.photos.count == 1)
    }

    @MainActor
    @Test func sendQueuedMessageNowRestoresAtOriginalIndexOnNotDeliveredWithoutRequeueingAtTail() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = AlwaysSteerTestTransport(
            sessionID: target.mainSessionID,
            supportsSteering: true,
            rejectsWithNotDelivered: true
        )
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        // Even with alwaysSteer == false (where steer's default allowQueueFallback would be true),
        // sendQueuedMessageNow MUST pass allowQueueFallback: false and restore the tapped row at index 0.
        model.alwaysSteer = false
        await model.showMain()
        let chat = target.mainSessionID
        #expect(model.enqueue("First queued", in: chat))
        #expect(model.enqueue("Second queued", in: chat))
        #expect(model.selected.queuedMessages.map(\.text) == ["First queued", "Second queued"])

        let firstID = try #require(model.selected.queuedMessages.first?.id)
        let sent = await model.sendQueuedMessageNow(firstID, in: chat)
        #expect(!sent)
        // Order & original ID preserved at index 0 (never moved to tail or duplicated).
        #expect(model.selected.queuedMessages.map(\.text) == ["First queued", "Second queued"])
        #expect(model.selected.queuedMessages.first?.id == firstID)
    }

    @MainActor
    @Test func sendQueuedMessageNowDispatchesTappedMessageWhenQueueIsPausedAndIdle() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "main", cwd: "/demo")
        let transport = PausedQueueSendNowTransport(sessionID: target.mainSessionID)
        let model = AgentChatModel(target: target, client: ACPClient(transport: transport))
        await model.showMain()
        let chat = target.mainSessionID

        // Start a turn, queue two follow-ups, then stop so queue pauses while idle.
        #expect(model.submit("Initial turn"))
        try await waitUntil { model.selected.working }
        #expect(model.enqueue("Head message", in: chat))
        #expect(model.enqueue("Tapped second message", in: chat))
        await model.stop()
        try await waitUntil { !model.selected.working && model.selected.queuePaused }
        #expect(model.selected.queuedMessages.map(\.text) == ["Head message", "Tapped second message"])

        // Tapping "Send now" on the SECOND row must dispatch THAT row specifically, leaving row 0 paused.
        let secondID = try #require(model.selected.queuedMessages.last?.id)
        let dispatched = await model.sendQueuedMessageNow(secondID, in: chat)
        #expect(dispatched)
        try await waitUntil { await transport.receivedPrompts.contains("Tapped second message") }
        #expect(model.selected.queuedMessages.map(\.text) == ["Head message"])
        #expect(model.selected.queuePaused)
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
    private let supportsSteeringAttachments: Bool
    private let acceptsImages: Bool
    private let stagesAttachments: Bool
    private let rejectsWithNotDelivered: Bool
    private(set) var steers: [String] = []
    private(set) var steerPrompts: [[JSON]] = []

    init(sessionID: String, supportsSteering: Bool, supportsSteeringAttachments: Bool = false,
         acceptsImages: Bool = false, stagesAttachments: Bool = false, rejectsWithNotDelivered: Bool = false) {
        self.sessionID = sessionID
        self.supportsSteering = supportsSteering
        self.supportsSteeringAttachments = supportsSteeringAttachments
        self.acceptsImages = acceptsImages
        self.stagesAttachments = stagesAttachments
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
            if supportsSteeringAttachments { meta["riptide.app/steering-attachments"] = .integer(1) }
            if stagesAttachments { meta["riptide.app/attachments"] = .integer(1) }
            var agentCapabilities: [String: JSON] = ["loadSession": .boolean(true), "_meta": .object(meta)]
            if acceptsImages {
                agentCapabilities["promptCapabilities"] = ["image": .boolean(true)]
            }
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": .object(agentCapabilities)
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
        case "riptide/stageAttachments":
            let paths: [JSON] = (packet["params"]?["files"]?.array ?? []).compactMap { file in
                file["name"]?.string.map { .string("/staged/\($0)") }
            }
            try emit(.reply(id, result: ["paths": .array(paths)]))
        case "_riptide/session/steer":
            if supportsSteering, !rejectsWithNotDelivered,
               let blocks = packet["params"]?["prompt"]?.array, !blocks.isEmpty {
                steerPrompts.append(blocks)
                try emit(.reply(id, result: ["status": "steered"]))
            } else if supportsSteering, !rejectsWithNotDelivered,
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

private actor PausedQueueSendNowTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let sessionID: String
    private var activePromptID: JSON?
    private(set) var receivedPrompts: [String] = []

    init(sessionID: String) {
        self.sessionID = sessionID
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    deinit { output.finish() }

    func send(_ message: Data) async throws {
        let packet = try JSONDecoder().decode(JSON.self, from: message)
        guard let method = packet["method"]?.string else { return }
        let id = packet["id"]
        switch method {
        case "initialize":
            if let id {
                try emit(.reply(id, result: [
                    "protocolVersion": .integer(1),
                    "agentCapabilities": ["loadSession": .boolean(true)],
                ]))
            }
        case "session/load":
            if let id { try emit(.reply(id, result: [:])) }
        case "session/prompt":
            let text = packet["params"]?["prompt"]?.array?.first?["text"]?.string ?? ""
            receivedPrompts.append(text)
            if receivedPrompts.count == 1 {
                activePromptID = id
            } else if let id {
                try emit(.reply(id, result: ["stopReason": "end_turn"]))
            }
        case "session/cancel":
            if let active = activePromptID {
                activePromptID = nil
                try emit(.reply(active, result: ["stopReason": "cancelled"]))
            }
            if let id { try emit(.reply(id, result: [:])) }
        default:
            if let id { try emit(.reply(id, result: [:])) }
        }
    }

    private func emit(_ packet: JSON) throws {
        output.yield(try JSONEncoder().encode(packet))
    }
}

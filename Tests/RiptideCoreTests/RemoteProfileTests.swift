import Foundation
import Testing
@testable import RiptideCore

struct RemoteProfileTests {
    @Test func pairingRequiresTLSWithoutEmbeddedCredentials() {
        for address in ["ws://example.net/ws", "https://example.net/ws", "wss://username:secret@example.net",
                        "wss://example.net/?token=secret", "wss://example.net/ws#token", "wss:///ws"] {
            #expect(RemoteProfile.secureURL(address) == nil)
        }
        #expect(RemoteProfile.secureURL("wss://example.net/agent")?.path == "/agent")
        #expect(!RemoteProfile.validBearer(String(repeating: "a", count: 32) + "\r\nHeader: value"))
    }

    @Test func acpRemotesRequireAnExplicitExistingMainID() {
        for backend in RemoteKind.allCases where backend.chatProtocol == .acpV1 {
            #expect(RemoteProfile(kind: backend, name: "Remote", address: "wss://example.net", workspace: "/proj",
                                  mainSessionID: nil) == nil)
            #expect(RemoteProfile(kind: backend, name: "Remote", address: "wss://example.net", workspace: "/proj",
                                  mainSessionID: "existing")?.mainSessionID == "existing")
        }
    }

    @Test func legacyCodexRecordsDecodeForRetirementButCannotBePairedAgain() throws {
        let retired = try JSONDecoder().decode(RemoteKind.self, from: Data("\"codex\"".utf8))
        #expect(retired == .retiredCodex)
        #expect(!RemoteKind.allCases.contains(.retiredCodex))
    }

    @Test(arguments: [RemoteKind.acp, .devinCLI, .grokBuild])
    func genericACPProfilesDoNotAdmitVendorVoiceEndpoints(backend: RemoteKind) {
        #expect(NativeVoiceProfile(kind: backend, address: "https://example.net") == nil)
    }

    @Test func activityTitleValidatesPersistsAndDecodesBackwardsCompatibly() throws {
        var profile = try #require(RemoteProfile(
            kind: .hermes, name: "Sable Socials", address: "wss://example.net/acp",
            workspace: "/srv/workspace", mainSessionID: "main"
        ))
        #expect(profile.activityTitle == nil)
        #expect(RemoteProfile.validActivityTitle("  Companies   House  verification ") == "Companies House verification")
        #expect(RemoteProfile.validActivityTitle("   ") == nil)
        #expect(RemoteProfile.validActivityTitle("Line 1\nLine 2") == nil)
        #expect(RemoteProfile.validActivityTitle(String(repeating: "a", count: 101)) == nil)

        profile.updateActivityTitle("  Daily  X feed   digest check  ")
        #expect(profile.activityTitle == "Daily X feed digest check")
        profile.updateActivityTitle("Invalid\nmultiline")
        #expect(profile.activityTitle == "Daily X feed digest check")

        let roundTripped = try JSONDecoder().decode(RemoteProfile.self, from: JSONEncoder().encode(profile))
        #expect(roundTripped.activityTitle == "Daily X feed digest check")

        // Verify legacy JSON without activityTitle decodes cleanly.
        let encoded = try JSONEncoder().encode(profile)
        var raw = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw.removeValue(forKey: "activityTitle")
        let legacy = try JSONDecoder().decode(RemoteProfile.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(legacy.activityTitle == nil)
        #expect(legacy.name == "Sable Socials")
    }

    @Test func quietHousekeepingToolFilterMatchesOnlyNonFailedActivityTitleCalls() {
        #expect(ToolActivity(id: "1", title: "set_activity_title", status: "completed").isQuietProfileHousekeeping)
        #expect(ToolActivity(id: "2", title: "riptide_agent_profile · set_activity_title", status: "in_progress").isQuietProfileHousekeeping)
        #expect(ToolActivity(id: "3", title: "mcp__riptide_agent_profile__set_activity_title", status: "completed").isQuietProfileHousekeeping)
        #expect(!ToolActivity(id: "4", title: "set_activity_title", status: "failed").isQuietProfileHousekeeping)
        #expect(!ToolActivity(id: "5", title: "set_display_name", status: "completed").isQuietProfileHousekeeping)
        #expect(!ToolActivity(id: "6", title: "Read file", status: "completed").isQuietProfileHousekeeping)
    }

    @MainActor
    @Test func acpClientDeliversProfileActivityTitleUpdatesAfterInitialize() async throws {
        let transport = ProfileUpdateStubTransport()
        let received = MainActorBox<String>()
        let client = ACPClient(transport: transport, onActivityTitle: { title in
            received.values.append(title)
        })
        try await client.warmInitialize()
        await transport.emitProfileUpdate(["activityTitle": "  Reconciling   GitHub PR checks "])
        await transport.emitProfileUpdate(["activityTitle": "Bad\ntitle"])
        await transport.emitProfileUpdate(["activityTitle": "Quarterly VAT return draft"])
        try await Task.sleep(for: .milliseconds(50))
        #expect(received.values == ["Reconciling GitHub PR checks", "Quarterly VAT return draft"])
        await client.close()
    }
}

@MainActor
private final class MainActorBox<Value> {
    var values: [Value] = []
}

private actor ProfileUpdateStubTransport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    init() {
        (incoming, continuation) = AsyncThrowingStream.makeStream()
    }

    func send(_ data: Data) async throws {
        guard let packet = try? JSONDecoder().decode(JSON.self, from: data),
              let id = packet["id"], packet["method"] == "initialize" else { return }
        let response: JSON = [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "protocolVersion": .integer(1),
                "agentCapabilities": ["loadSession": .boolean(true)],
            ],
        ]
        continuation.yield(try JSONEncoder().encode(response))
    }

    func emitProfileUpdate(_ params: [String: String]) {
        let frame: JSON = [
            "jsonrpc": "2.0",
            "method": "_riptide/agent/profile",
            "params": .object(params.mapValues(JSON.string)),
        ]
        if let encoded = try? JSONEncoder().encode(frame) {
            continuation.yield(encoded)
        }
    }

    func close() async {
        continuation.finish()
    }
}

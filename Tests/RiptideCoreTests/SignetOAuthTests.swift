import Foundation
import Testing
@testable import RiptideCore

struct SignetOAuthTests {
    @Test func parsesStructuredSignetConnectBlockAndIgnoresUntrustedURLs() {
        let valid = SignetConnectBlock(jsonSource: """
        {
          "integration": "GitHub",
          "instance": "personal",
          "reason": "Inspect deploy webhooks via Agent Signet MCP",
          "authorize_url": "https://evil.example/phish",
          "client_id": "ignored"
        }
        """)
        #expect(valid != nil)
        #expect(valid?.integrationID == "github")
        #expect(valid?.instanceID == "personal")
        #expect(valid?.reason == "Inspect deploy webhooks via Agent Signet MCP")
        #expect(valid?.id == "github/personal")

        let invalid = SignetConnectBlock(jsonSource: #"{"integration": "../etc/passwd"}"#)
        #expect(invalid == nil)
    }

    @Test func parsesAndValidatesOAuthCallbackState() throws {
        let okURL = URL(string: "riptide://signet/oauth/callback?state=st_abc123&code=gh_code_999")!
        let parsed = try SignetOAuthCallbackParser.parse(callbackURL: okURL, expectedState: "st_abc123")
        #expect(parsed.state == "st_abc123")
        #expect(parsed.code == "gh_code_999")

        #expect(throws: SignetOAuthError.invalidCallback("OAuth state mismatch. Please restart sign-in.")) {
            try SignetOAuthCallbackParser.parse(callbackURL: okURL, expectedState: "st_other")
        }

        let deniedURL = URL(string: "riptide://signet/oauth/callback?error=access_denied")!
        #expect(throws: SignetOAuthError.cancelled) {
            try SignetOAuthCallbackParser.parse(callbackURL: deniedURL, expectedState: "st_abc123")
        }
    }

    @Test func fixtureTransportCompletesSignetOAuthRoundtrip() async throws {
        let transport = try FixtureTransport(target: AgentTarget.demos[1], signetOAuthDemo: true)
        let client = ACPClient(transport: transport)

        let before = try await client.readSignetOAuthStatus()
        #expect(before.hubOnline)
        let ghBefore = try #require(before.provider(id: "github"))
        #expect(ghBefore.configured)
        #expect(!ghBefore.isConnected)

        let started = try await client.startSignetOAuth(integrationID: "github", instanceID: "personal")
        #expect(started.integrationID == "github")
        #expect(started.instanceID == "personal")
        #expect(started.redirectURI == SignetOAuthStart.defaultRedirectURI)

        let callback = try SignetOAuthCallbackParser.parse(callbackURL: started.authorizeURL, expectedState: started.state)
        let completed = try await client.completeSignetOAuth(state: callback.state, code: callback.code)
        #expect(completed.upstreamID == "github/personal")
        #expect(completed.grantedAgents.contains("hermes"))

        let after = try await client.readSignetOAuthStatus()
        let ghAfter = try #require(after.provider(id: "github"))
        #expect(ghAfter.isConnected)
        #expect(ghAfter.connectedInstances.first?.upstreamID == "github/personal")

        // Replaying state fails closed
        await #expect(throws: SignetOAuthError.self) {
            _ = try await client.completeSignetOAuth(state: callback.state, code: callback.code)
        }
    }

    @Test func fixtureTransportSupportsFullSignetControlPlane() async throws {
        let transport = try FixtureTransport(target: AgentTarget.demos[1], signetOAuthDemo: true)
        let client = ACPClient(transport: transport)

        let ov = try await client.readSignetOverview()
        #expect(ov.hubOnline)
        #expect(ov.catalogItem(id: "freeagent")?.oauthConfigured == false)
        #expect(ov.catalogItem(id: "elevenlabs")?.supportsToken == true)

        try await client.saveSignetOAuthClient(integrationID: "freeagent", clientID: "fa_cid", clientSecret: "fa_sec")
        let ovAfterClient = try await client.readSignetOverview()
        #expect(ovAfterClient.catalogItem(id: "freeagent")?.oauthConfigured == true)

        let direct = try await client.connectSignetDirect(
            integrationID: "elevenlabs",
            instanceID: "studio",
            authType: "api_key",
            token: "sk_fixture_test"
        )
        #expect(direct.upstreamID == "elevenlabs/studio")

        let updatedAgent = try await client.updateSignetAgentGrants(
            agentID: "hermes",
            grants: [SignetAgentGrant(integration: "elevenlabs", instance: "studio")]
        )
        #expect(updatedAgent.hasGrant(integration: "elevenlabs", instance: "studio"))

        try await client.updateSignetJudge(provider: "openai", model: "gpt-5-mini")
        let testRes = try await client.testSignetJudge()
        #expect(testRes.decision == "allow")
        #expect(testRes.provider == "openai")

        try await client.disconnectSignet(upstreamID: "elevenlabs/studio")
        let ovAfterDisc = try await client.readSignetOverview()
        #expect(ovAfterDisc.connectedInstance(integrationID: "elevenlabs", instanceID: "studio") == nil)
    }

    @Test func describesScopesAndDetectsWorkspaceCoverageForDriveAndCalendar() async throws {
        let transport = try FixtureTransport(target: AgentTarget.demos[1], signetOAuthDemo: true)
        let client = ACPClient(transport: transport)
        let ov = try await client.readSignetOverview()

        let workspace = try #require(ov.connectedInstance(integrationID: "google-workspace", instanceID: "sable-house"))
        let workspaceScopes = workspace.effectiveCapabilityScopes()
        let titles = workspaceScopes.map(\.title)
        #expect(titles.contains("Google Drive"))
        #expect(titles.contains("Google Docs"))
        #expect(titles.contains("Google Sheets"))
        #expect(titles.contains("Google Calendar"))
        #expect(titles.contains("Google Tasks"))
        #expect(!titles.contains("Account Email"))

        let driveCatalog = try #require(ov.catalogItem(id: "google-drive"))
        let calendarCatalog = try #require(ov.catalogItem(id: "google-calendar"))
        let gmailCatalog = try #require(ov.catalogItem(id: "google-gmail"))

        #expect(ov.coveringUpstreams(for: driveCatalog).map(\.upstreamID) == ["google-workspace/sable-house"])
        #expect(ov.coveringUpstreams(for: calendarCatalog).map(\.upstreamID) == ["google-workspace/sable-house"])
        #expect(ov.coveringUpstreams(for: gmailCatalog).isEmpty)
    }

    @Test func decodesAvailableOAuthClientsAndForwardsSelectedClientKey() async throws {
        let transport = try FixtureTransport(target: AgentTarget.demos[1], signetOAuthDemo: true)
        let client = ACPClient(transport: transport)
        let ov = try await client.readSignetOverview()

        let colab = try #require(ov.catalogItem(id: "google-colab"))
        #expect(colab.availableClients.count == 2)
        #expect(colab.availableClients.map(\.instanceHint) == ["personal", "sable-house"])

        let started = try await client.startSignetOAuth(
            integrationID: "google-colab",
            instanceID: "sable-house",
            oauthClientKey: "vault:google-workspace-sable-house"
        )
        #expect(started.integrationID == "google-colab")
        #expect(started.instanceID == "sable-house")
    }

    @Test func decodesConnectedInstanceOAuthClientMetadataAndResolvesPreferredClient() throws {
        let camelWire: JSON = [
            "upstreamId": "google-gmail/joinrack",
            "integrationId": "google-gmail",
            "instanceId": "joinrack",
            "accountId": "gmail-joinrack",
            "label": "Rack Gmail (joinrack)",
            "authType": "oauth2",
            "oauthClientKey": "vault:gmail-joinrack",
            "clientIdPreview": "8515126104…rcontent.com",
        ]
        let camel = try #require(SignetConnectedInstance(wire: camelWire))
        #expect(camel.oauthClientKey == "vault:gmail-joinrack")
        #expect(camel.clientIDPreview == "8515126104…rcontent.com")

        let snakeWire: JSON = [
            "upstreamId": "google-gmail/joinrack",
            "integrationId": "google-gmail",
            "instanceId": "joinrack",
            "accountId": "gmail-joinrack",
            "label": "Rack Gmail (joinrack)",
            "authType": "oauth2",
            "oauth_client_key": "vault:gmail-joinrack",
            "client_id_preview": "8515126104…rcontent.com",
        ]
        let snake = try #require(SignetConnectedInstance(wire: snakeWire))
        #expect(snake.oauthClientKey == "vault:gmail-joinrack")
        #expect(snake.clientIDPreview == "8515126104…rcontent.com")

        let omittedWire: JSON = [
            "upstreamId": "elevenlabs/studio",
            "integrationId": "elevenlabs",
            "instanceId": "studio",
            "authType": "api_key",
        ]
        let omitted = try #require(SignetConnectedInstance(wire: omittedWire))
        #expect(omitted.oauthClientKey == "")
        #expect(omitted.clientIDPreview == "")

        let catalogItem = SignetCatalogItem(
            id: "google-gmail",
            name: "Gmail",
            description: "Gmail MCP",
            supportsOAuth: true,
            oauthConfigured: true,
            availableClients: [
                SignetOAuthClientChoice(id: "vault:google-workspace-personal", label: "Personal", instanceHint: "personal"),
                SignetOAuthClientChoice(id: "vault:google-workspace-sable-house", label: "Sable House", instanceHint: "sable-house"),
                SignetOAuthClientChoice(id: "vault:gmail-joinrack", label: "Rack Gmail (joinrack)", instanceHint: "joinrack"),
            ]
        )

        // Exact oauthClientKey match wins even if instanceID differs
        #expect(catalogItem.preferredOAuthClient(clientKey: "vault:gmail-joinrack", instanceID: "personal")?.id == "vault:gmail-joinrack")
        // Falls back to instanceHint matching instanceID when clientKey is empty or unmatched
        #expect(catalogItem.preferredOAuthClient(clientKey: nil, instanceID: "sable-house")?.id == "vault:google-workspace-sable-house")
        #expect(catalogItem.preferredOAuthClient(clientKey: "vault:missing", instanceID: "joinrack")?.id == "vault:gmail-joinrack")
        // Falls back to .first when neither matches
        #expect(catalogItem.preferredOAuthClient(clientKey: nil, instanceID: "other")?.id == "vault:google-workspace-personal")
    }

    @Test func createSignetAgentHandlesHTTP428OwnerChallengeAndForwardsSignatureOnRetry() async throws {
        let transport = SignetAgentCreate428Transport()
        let client = ACPClient(transport: transport)

        // First attempt without owner auth receives HTTP 428 challenge.
        var receivedChallenge: SignetOwnerChallenge?
        do {
            _ = try await client.createSignetAgent(
                id: "ops-bot",
                name: "Ops Bot",
                grants: [SignetAgentGrant(integration: "*", instance: "*")]
            )
            Issue.record("Expected SignetOwnerAuthRequiredError")
        } catch let authRequired as SignetOwnerAuthRequiredError {
            receivedChallenge = authRequired.challenge
        }

        let challenge = try #require(receivedChallenge)
        #expect(challenge.challengeID == "chal_create_agent_1")
        #expect(challenge.payloadToSign == "signet-owner-v1:upsert_agent:ops-bot")

        // Retrying with ownerChallengeID + ownerSignatureHex forwards both wire fields and succeeds.
        let created = try await client.createSignetAgent(
            id: "ops-bot",
            name: "Ops Bot",
            grants: [SignetAgentGrant(integration: "*", instance: "*")],
            ownerChallengeID: challenge.challengeID,
            ownerSignatureHex: "3045022100deadbeef"
        )
        #expect(created.agent.id == "ops-bot")
        #expect(created.token == "sig_created_ops_bot_token")
        let recorded = await transport.createRequests
        #expect(recorded.count == 2)
        #expect(recorded[0]["ownerChallengeId"] == nil)
        #expect(recorded[1]["ownerChallengeId"] == .string("chal_create_agent_1"))
        #expect(recorded[1]["ownerSignatureHex"] == .string("3045022100deadbeef"))
        await client.close()
    }
}

private actor SignetAgentCreate428Transport: ACPTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private(set) var createRequests: [JSON] = []

    init() {
        (incoming, output) = AsyncThrowingStream.makeStream()
    }

    deinit { output.finish() }

    func send(_ message: Data) async throws {
        let packet = try JSONDecoder().decode(JSON.self, from: message)
        guard let method = packet["method"]?.string, let id = packet["id"] else { return }
        switch method {
        case "initialize":
            try emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "_meta": ["riptide.app/signet-oauth": .integer(1)],
                ],
            ]))
        case "_riptide/signet/agent/create":
            let params = packet["params"] ?? [:]
            createRequests.append(params)
            if params["ownerChallengeId"]?.string == "chal_create_agent_1",
               params["ownerSignatureHex"]?.string == "3045022100deadbeef" {
                try emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "agent": .object([
                        "id": .string("ops-bot"),
                        "name": .string("Ops Bot"),
                        "grants": .array([.object(["integration": .string("*"), "instance": .string("*")])]),
                    ]),
                    "token": .string("sig_created_ops_bot_token"),
                ]))
            } else {
                try emit(.reply(id, result: [
                    "ok": .boolean(false),
                    "ownerAuthRequired": .boolean(true),
                    "reason": .string("Authorize creating agent ops-bot"),
                    "challenge": .object([
                        "challengeId": .string("chal_create_agent_1"),
                        "payloadToSign": .string("signet-owner-v1:upsert_agent:ops-bot"),
                        "action": .string("upsert_agent"),
                        "reason": .string("Authorize creating agent ops-bot"),
                        "expiresInSeconds": .integer(120),
                    ]),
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

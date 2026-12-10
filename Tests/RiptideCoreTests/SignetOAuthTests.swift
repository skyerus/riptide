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
}

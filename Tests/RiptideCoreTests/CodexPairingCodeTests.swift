import Foundation
import Testing
@testable import RiptideCore

struct CodexPairingCodeTests {
    private let address = "wss://codex-pairing.example.invalid:8443/agent"
    private let token = "fixture-" + String(repeating: "x", count: 40)

    @Test func roundTripsAnEndpointWithAnOptionalDisplayName() throws {
        let generated = try #require(CodexPairingCode(address: address, name: " Fictional Mac 🧪 ", token: token))
        let encoded = try generated.encoded()
        let imported = try #require(CodexPairingCode("\n\(encoded)\n"))
        #expect(imported.address == address)
        #expect(imported.name == "Fictional Mac 🧪")
        guard case .legacyBearer(let bearer) = imported.credential else {
            Issue.record("Expected a legacy bearer.")
            return
        }
        #expect(bearer == token)
        let unnamed = try #require(CodexPairingCode(address: address, name: nil, token: token))
        #expect(CodexPairingCode(try unnamed.encoded())?.name == nil)
    }

    @Test func rejectsUnversionedUnrelatedAndOversizedCodes() {
        #expect(CodexPairingCode("https://chatgpt.com/fixture") == nil)
        #expect(CodexPairingCode(code(version: "2")) == nil)
        #expect(CodexPairingCode("riptide-codex-pairing/1:{broken") == nil)
        #expect(CodexPairingCode(code(token: String(repeating: "x", count: 8_192))) == nil)
    }

    @Test func rejectsInvalidFieldsBeforeTheyCanReachTheForm() {
        for endpoint in ["ws://codex-pairing.example.invalid", "https://codex-pairing.example.invalid",
                         "wss://user:password@codex-pairing.example.invalid", "wss://codex-pairing.example.invalid?q=token",
                         "wss://codex-pairing.example.invalid/#untrusted", "wss://",
                         "wss://codex-pairing.example.invalid:0", "wss://codex-pairing.example.invalid:65536",
                         "wss://codex-pairing.example.invalid:999999999999999999999",
                         "wss://codex-pairing.example.invalid%5c/agent",
                         "wss://codex-pairing.example.invalid/has space",
                         "wss://codex-pairing.example.invalid/" + String(repeating: "🚲", count: 400)] {
            #expect(CodexPairingCode(code(address: endpoint)) == nil)
        }
        #expect(CodexPairingCode(code(token: "too-short")) == nil)
        #expect(CodexPairingCode(code(token: token + " ")) == nil)
        #expect(CodexPairingCode(code(name: "line\nbreak")) == nil)
    }

    @Test func versionTwoIsBoundToTheCodexRouteAndCanonicalSecret() throws {
        let secret = CodexPairingCode.encodeDeviceSecret(Data(repeating: 255, count: 32))
        let fixture = "wss://codex-pairing.example.invalid:8443/codex"
        let code = try #require(CodexPairingCode(invitationCode(endpoint: fixture, invitation: secret)))
        guard case .invitation(let invite) = code.credential else {
            Issue.record("Expected an invitation.")
            return
        }
        #expect(invite == secret)
        #expect(code.address == fixture)
        let encoded = try code.encoded()
        #expect(!encoded.contains("token"))
        let attempt = try #require(CodexPairingRedemption(code: code))
        #expect(attempt.matches(code))
        #expect(CodexPairingCode.validDeviceSecret(attempt.deviceCredential))
        #expect(attempt.deviceCredential != secret)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture.replacingOccurrences(of: "wss:", with: "ws:"), invitation: secret)) == nil)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture + "?next=example.invalid", invitation: secret)) == nil)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture + "/pair", invitation: secret)) == nil)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture.replacingOccurrences(of: "/codex", with: "/co%64ex"), invitation: secret)) == nil)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture, invitation: secret + "=")) == nil)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture, invitation: String(secret.dropLast()) + "9")) == nil)
        #expect(CodexPairingCode(invitationCode(endpoint: fixture, invitation: secret).replacingOccurrences(of: "\"invitation\"", with: "\"token\"")) == nil)
        let otherHost = try #require(CodexPairingCode(invitationCode(endpoint: fixture.replacingOccurrences(of: ":8443", with: ":8444"), invitation: secret)))
        #expect(!attempt.matches(otherHost))
    }

    private func invitationCode(endpoint: String, invitation: String) -> String {
        let fields = ["endpoint": endpoint, "name": "Fixture Mac", "invitation": invitation]
        let encoded = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
        return "riptide-codex-pairing/2:" + String(decoding: encoded, as: UTF8.self)
    }

    @Test func versionThreeBindsTheInvitationToPinnedSSH() throws {
        let endpoint = "ssh://codex@example.invalid:2222"
        let secret = CodexPairingCode.encodeDeviceSecret(Data(repeating: 0, count: 32))
        let fingerprint = "SHA256:" + Data(repeating: 1, count: 32).base64EncodedString().dropLast()
        func code(address: String, pin: String) -> String {
            #"riptide-codex-pairing/3:{"endpoint":"\#(address)","sshHostFingerprint":"\#(pin)","invitation":"\#(secret)"}"#
        }
        let parsed = try #require(CodexPairingCode(code(address: endpoint, pin: fingerprint)))
        #expect(parsed.sshHostFingerprint == fingerprint)
        #expect(CodexPairingCode(try parsed.encoded())?.address == endpoint)
        #expect(CodexPairingCode(code(address: endpoint, pin: "unknown")) == nil)
        #expect(CodexPairingCode(code(address: endpoint + "/command", pin: fingerprint)) == nil)
        #expect(CodexPairingCode(code(address: "wss://example.invalid/codex", pin: fingerprint)) == nil)
        #expect(CodexPairingCode(code(address: endpoint, pin: fingerprint).replacingOccurrences(of: "/3:", with: "/2:")) == nil)
        let attempt = try #require(CodexPairingRedemption(code: parsed))
        let differentPin = "SHA256:" + Data(repeating: 0, count: 32).base64EncodedString().dropLast()
        let other = try #require(CodexPairingCode(code(address: endpoint, pin: differentPin)))
        #expect(!attempt.matches(other))
        #expect(attempt.matches(parsed))
    }

    private func code(version: String = "1", address: String? = nil, name: String = "Fixture Mac", token: String? = nil) -> String {
        let fields = ["endpoint": address ?? self.address, "name": name, "token": token ?? self.token]
        let encoded = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
        return "riptide-codex-pairing/\(version):" + String(decoding: encoded, as: UTF8.self)
    }
}

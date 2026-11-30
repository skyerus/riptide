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
        #expect(imported.token == token)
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

    private func code(version: String = "1", address: String? = nil, name: String = "Fixture Mac", token: String? = nil) -> String {
        let fields = ["endpoint": address ?? self.address, "name": name, "token": token ?? self.token]
        let encoded = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
        return "riptide-codex-pairing/\(version):" + String(decoding: encoded, as: UTF8.self)
    }
}

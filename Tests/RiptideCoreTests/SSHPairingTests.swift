import Foundation
import Testing
@testable import RiptideCore

@Suite struct SSHPairingTests {
    @Test func pinnedSSHProfilesKeepCodexAndACPDeviceCredentialsSeparate() throws {
        let pin = "SHA256:" + Data(repeating: 7, count: 32).base64EncodedString().dropLast()
        let profile = try #require(RemoteProfile(kind: .hermes, name: "Hermes", address: "ssh://agent@example.invalid:2222",
                                                 workspace: "/work", mainSessionID: "main", sshHostFingerprint: pin))
        let decoded = try JSONDecoder().decode(RemoteProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)
        #expect(CodexLocalEndpoint(remote: profile, bearer: SSHDeviceIdentity().privateCredential) == nil)
        let codex = try #require(RemoteProfile(kind: .codex, name: "Codex", address: profile.address,
                                               workspace: "/work", mainSessionID: nil, sshHostFingerprint: pin))
        let identity = SSHDeviceIdentity()
        let bearer = CodexPairingCode.encodeDeviceSecret(Data(repeating: 0, count: 32))
        let credential = CodexConnectionTransport.storedCredential(identity: identity, bearer: bearer)
        #expect(CodexLocalEndpoint(remote: codex, bearer: identity.privateCredential) == nil)
        #expect(CodexLocalEndpoint(remote: codex, bearer: bearer) == nil)
        #expect(CodexLocalEndpoint(remote: codex, bearer: credential)?.workspace == "/work")
        #expect(codex.makeACPClient(credential: identity.privateCredential) == nil)
        #expect(profile.makeACPClient(credential: credential) == nil)
        for invalid in ["ssh://example.invalid", "ssh://agent:password@example.invalid", "ssh://agent@example.invalid/run",
                        "ssh://agent@example.invalid:0", "ssh://agent@example.invalid?token=abc", "ws://agent@example.invalid"] {
            #expect(RemoteProfile(kind: .hermes, name: "Hermes", address: invalid,
                                 workspace: "/work", mainSessionID: "main", sshHostFingerprint: pin) == nil)
        }
        #expect(RemoteProfile(kind: .hermes, name: "Hermes", address: profile.address,
                             workspace: "/work", mainSessionID: "main", sshHostFingerprint: "trust-on-first-use") == nil)
    }

    @Test func codexProjectsKeepTheHostPinAcrossRestarts() throws {
        let address = "ssh://codex@example.invalid"
        let pin = "SHA256:" + Data(repeating: 7, count: 32).base64EncodedString().dropLast()
        let host = try #require(CodexRemoteHost(name: "Mac", address: address, accountFingerprint: "account",
                                                 sshHostFingerprint: pin))
        let decoded = try JSONDecoder().decode(CodexRemoteHost.self, from: JSONEncoder().encode(host))
        let project = try #require(CodexProject(.object(["id": .string("project"), "name": .string("Project"), "roots": .array([])])))
        let profile = RemoteProfile(host: decoded, project: project)
        #expect(decoded == host)
        #expect(profile.sshHostFingerprint == pin)
        #expect(profile.codexHostID == host.id)
        #expect(CodexRemoteHost(name: "Mac", address: address, accountFingerprint: "account") == nil)
        let legacy = try JSONDecoder().decode(CodexRemoteHost.self,
            from: Data(#"{"id":"00000000-0000-0000-0000-000000000001","name":"Mac","address":"wss://mac.example.invalid/codex","accountFingerprint":"account"}"#.utf8))
        #expect(legacy.sshHostFingerprint == nil)
    }

    @Test func deviceIdentityRestoresWithoutSharingItsPrivateKey() throws {
        let identity = SSHDeviceIdentity()
        let restored = try #require(SSHDeviceIdentity(privateCredential: identity.privateCredential))
        #expect(restored.publicKey == identity.publicKey)
        #expect(identity.publicKey.hasPrefix("ssh-ed25519 "))
        #expect(!identity.publicKey.contains(identity.privateCredential))
    }
}

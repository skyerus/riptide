import Foundation

/// An import format for the Codex pairing form. Decoding never connects or persists a credential.
public struct CodexPairingCode: Sendable {
    public enum Credential: Sendable {
        case legacyBearer(String)
        case invitation(String)
    }

    private static let legacyPrefix = "riptide-codex-pairing/1:"
    private static let invitationPrefix = "riptide-codex-pairing/2:"
    private static let sshPrefix = "riptide-codex-pairing/3:"
    private static let maximumBytes = 8_192

    public let address: String
    public let name: String?
    public let credential: Credential
    public let sshHostFingerprint: String?

    private struct Fields: Codable {
        let endpoint: String
        let name: String?
        let token: String?
        let invitation: String?
        let sshHostFingerprint: String?
    }

    public init?(address: String, name: String?, token: String) {
        self.init(address: address, name: name, credential: .legacyBearer(token))
    }

    private init?(address: String, name: String?, credential: Credential, sshHostFingerprint: String? = nil) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbiddenCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard address.utf8.count <= 2_048,
              address.rangeOfCharacter(from: forbiddenCharacters) == nil,
              !address.contains("\\") else { return nil }
        if let sshHostFingerprint {
            guard case .invitation(let invitation) = credential, Self.validDeviceSecret(invitation),
                  let endpoint = RemotePairingFields.sshEndpoint(address),
                  let pin = RemotePairingFields.sshFingerprint(sshHostFingerprint) else { return nil }
            self.address = endpoint.url.absoluteString
            self.sshHostFingerprint = pin
        } else {
            guard let url = RemotePairingFields.secureURL(address),
                  let host = url.host(percentEncoded: false), host.rangeOfCharacter(from: forbiddenCharacters) == nil,
                  !host.contains("\\"), url.absoluteString.utf8.count <= 2_048,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            if parts.rangeOfPort != nil {
                guard let port = parts.port, (1...65_535).contains(port) else { return nil }
            }
            switch credential {
            case .legacyBearer(let token):
                guard RemotePairingFields.validBearer(token) else { return nil }
            case .invitation(let invitation):
                guard parts.percentEncodedPath == "/codex", Self.validDeviceSecret(invitation) else { return nil }
            }
            self.address = url.absoluteString
            self.sshHostFingerprint = nil
        }
        if let name {
            guard let normalized = RemotePairingFields.validDisplayName(name) else { return nil }
            self.name = normalized
        } else {
            self.name = nil
        }
        self.credential = credential
    }

    public init?(_ code: String) {
        guard code.utf8.count <= Self.maximumBytes else { return nil }
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix: String
        if code.hasPrefix(Self.invitationPrefix) { prefix = Self.invitationPrefix }
        else if code.hasPrefix(Self.sshPrefix) { prefix = Self.sshPrefix }
        else if code.hasPrefix(Self.legacyPrefix) { prefix = Self.legacyPrefix }
        else { return nil }
        guard let fields = try? JSONDecoder().decode(Fields.self, from: Data(code.dropFirst(prefix.count).utf8)) else { return nil }
        if prefix == Self.sshPrefix, let invitation = fields.invitation, fields.token == nil,
           let fingerprint = fields.sshHostFingerprint {
            self.init(address: fields.endpoint, name: fields.name, credential: .invitation(invitation),
                      sshHostFingerprint: fingerprint)
        } else if prefix == Self.invitationPrefix, let invitation = fields.invitation, fields.token == nil,
                  fields.sshHostFingerprint == nil {
            self.init(address: fields.endpoint, name: fields.name, credential: .invitation(invitation))
        } else if prefix == Self.legacyPrefix, let token = fields.token, fields.invitation == nil, fields.sshHostFingerprint == nil {
            self.init(address: fields.endpoint, name: fields.name, credential: .legacyBearer(token))
        } else {
            return nil
        }
    }

    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let prefix: String
        let fields: Fields
        switch credential {
        case .legacyBearer(let token):
            prefix = Self.legacyPrefix
            fields = Fields(endpoint: address, name: name, token: token, invitation: nil, sshHostFingerprint: nil)
        case .invitation(let invitation):
            prefix = sshHostFingerprint == nil ? Self.invitationPrefix : Self.sshPrefix
            fields = Fields(endpoint: address, name: name, token: nil, invitation: invitation,
                            sshHostFingerprint: sshHostFingerprint)
        }
        return prefix + String(decoding: try encoder.encode(fields), as: UTF8.self)
    }

    static func encodeDeviceSecret(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func validDeviceSecret(_ secret: String) -> Bool {
        guard secret.utf8.count == 43,
              let data = Data(base64Encoded: secret.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "=") else { return false }
        return data.count == 32 && encodeDeviceSecret(data) == secret
    }
}

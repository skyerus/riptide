import Foundation

/// An import format for the Codex pairing form. Decoding never connects or persists a credential.
public struct CodexPairingCode: Sendable {
    private static let prefix = "riptide-codex-pairing/1:"
    private static let maximumBytes = 8_192

    public let address: String
    public let name: String?
    public let token: String

    private struct Fields: Codable {
        let endpoint: String
        let name: String?
        let token: String
    }

    public init?(address: String, name: String?, token: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbiddenCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard address.utf8.count <= 2_048,
              address.rangeOfCharacter(from: forbiddenCharacters) == nil,
              !address.contains("\\"),
              let url = RemotePairingFields.secureURL(address),
              let host = url.host(percentEncoded: false), host.rangeOfCharacter(from: forbiddenCharacters) == nil,
              !host.contains("\\"),
              url.absoluteString.utf8.count <= 2_048,
              RemotePairingFields.validBearer(token) else { return nil }
        if let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.rangeOfPort != nil {
            guard let port = parts.port, (1...65_535).contains(port) else { return nil }
        }
        if let name {
            guard let normalized = RemotePairingFields.validDisplayName(name) else { return nil }
            self.name = normalized
        } else {
            self.name = nil
        }
        self.address = url.absoluteString
        self.token = token
    }

    public init?(_ code: String) {
        guard code.utf8.count <= Self.maximumBytes else { return nil }
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.hasPrefix(Self.prefix),
              let fields = try? JSONDecoder().decode(Fields.self, from: Data(code.dropFirst(Self.prefix.count).utf8))
        else { return nil }
        self.init(address: fields.endpoint, name: fields.name, token: fields.token)
    }

    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let fields = Fields(endpoint: address, name: name, token: token)
        return Self.prefix + String(decoding: try encoder.encode(fields), as: UTF8.self)
    }
}

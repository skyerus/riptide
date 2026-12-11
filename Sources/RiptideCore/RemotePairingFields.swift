import Foundation

enum RemotePairingFields {
    static let maximumBearerBytes = 4_096

    static func validDisplayName(_ proposed: String) -> String? {
        guard !proposed.unicodeScalars.contains(where: {
            [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }) else { return nil }
        let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...80).contains(name.unicodeScalars.count) ? name : nil
    }

    static func validActivityTitle(_ proposed: String) -> String? {
        guard !proposed.unicodeScalars.contains(where: {
            [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }) else { return nil }
        let title = proposed
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return (1...100).contains(title.unicodeScalars.count) ? title : nil
    }

    static func secureURL(_ address: String) -> URL? {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: normalized), parts.scheme == "wss",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url else { return nil }
        return url
    }

    static func validBearer(_ value: String) -> Bool {
        (32...maximumBearerBytes).contains(value.utf8.count) &&
            value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.~+/=".contains($0)) }
    }

    static func sshEndpoint(_ address: String) -> (url: URL, host: String, port: Int, username: String)? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "ssh", let host = parts.host, !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !host.contains("\\"),
              let username = parts.user,
              username.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$"#, options: .regularExpression) != nil,
              parts.password == nil, parts.query == nil, parts.fragment == nil, parts.path.isEmpty,
              parts.rangeOfPort == nil || parts.port != nil,
              let url = parts.url, (1...65_535).contains(parts.port ?? 22) else { return nil }
        return (url, host, parts.port ?? 22, username)
    }

    static func sshFingerprint(_ input: String) -> String? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.hasPrefix("SHA256:"),
              let bytes = Data(base64Encoded: String(input.dropFirst(7)) + "="), bytes.count == 32,
              input == "SHA256:" + bytes.base64EncodedString().dropLast() else { return nil }
        return input
    }
}

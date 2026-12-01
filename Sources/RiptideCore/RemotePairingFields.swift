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
}

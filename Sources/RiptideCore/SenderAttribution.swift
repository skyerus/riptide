import Foundation

public struct ParsedSenderMessage: Equatable, Sendable {
    public let sender: String?
    public let body: String

    public init(sender: String?, body: String) {
        self.sender = sender
        self.body = body
    }
}

public enum SenderAttribution {
    public static let wireMetadataKey = "riptide.app/sender"
    public static let prefix = "[Riptide sender: "
    public static let suffix = "]"
    public static let maxNameLength = 64

    /// Validate a host-authenticated or parsed human sender display name.
    public static func validName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxNameLength else { return nil }
        let forbidden: Set<Character> = ["[", "]", "\"", "`", "\\", "$"]
        guard !trimmed.contains(where: { forbidden.contains($0) }),
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        return trimmed
    }

    /// Format the wire prefix line for a validated sender name.
    public static func formatHeader(_ sender: String) -> String? {
        guard let name = validName(sender) else { return nil }
        return "\(prefix)\(name)\(suffix)"
    }

    /// Stamp a message body with a validated sender header.
    public static func stamp(_ text: String, sender: String) -> String {
        guard let header = formatHeader(sender) else { return text }
        return text.isEmpty ? header : "\(header)\n\(text)"
    }

    /// Deterministically parse at most one leading `[Riptide sender: <name>]` header from a user message.
    /// Nested or spoofed headers remain literal message body text.
    public static func parse(_ rawText: String) -> ParsedSenderMessage {
        guard rawText.hasPrefix(prefix) else {
            return ParsedSenderMessage(sender: nil, body: rawText)
        }
        let afterPrefix = rawText.dropFirst(prefix.count)
        let firstLineEnd = afterPrefix.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) ?? afterPrefix.endIndex
        let headerRemainder = afterPrefix[..<firstLineEnd]
        guard headerRemainder.hasSuffix(suffix) else {
            return ParsedSenderMessage(sender: nil, body: rawText)
        }
        let rawName = String(headerRemainder.dropLast(suffix.count))
        guard let validated = validName(rawName), validated == rawName else {
            return ParsedSenderMessage(sender: nil, body: rawText)
        }
        let bodyStart = firstLineEnd < rawText.endIndex ? rawText.index(after: firstLineEnd) : firstLineEnd
        return ParsedSenderMessage(sender: validated, body: String(rawText[bodyStart...]))
    }

    /// Return true when a user message should render as this device's own outgoing message.
    /// Unstamped user messages remain outgoing for single-user and legacy history compatibility.
    public static func isLocalSender(_ messageSender: String?, localSender: String?) -> Bool {
        guard let messageSender = validName(messageSender) else { return true }
        guard let localSender = validName(localSender) else { return false }
        return messageSender.localizedCaseInsensitiveCompare(localSender) == .orderedSame
    }
}

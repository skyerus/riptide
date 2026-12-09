import CryptoKit
import Foundation

public enum ActionCardKind: String, Codable, Equatable, Hashable, Sendable {
    case approval
    case review
    case choice
    case input
    case info
    case browser

    public var defaultActions: [ActionCardAction] {
        switch self {
        case .approval:
            [
                ActionCardAction(id: "approve", label: "Approve", style: .primary),
                ActionCardAction(id: "edit", label: "Edit", style: .secondary, collectsInput: true),
                ActionCardAction(id: "reject", label: "Reject", style: .destructive),
            ]
        case .review:
            [
                ActionCardAction(id: "approve", label: "Approve", style: .primary),
                ActionCardAction(id: "request_changes", label: "Request changes", style: .secondary, collectsInput: true),
                ActionCardAction(id: "dismiss", label: "Dismiss", style: .destructive),
            ]
        case .input:
            [
                ActionCardAction(id: "submit", label: "Submit", style: .primary, collectsInput: true),
                ActionCardAction(id: "cancel", label: "Cancel", style: .secondary),
            ]
        case .browser:
            [
                ActionCardAction(id: "open_browser", label: "Open Browser", style: .primary),
            ]
        case .choice, .info:
            []
        }
    }
}

public enum ActionCardButtonStyle: String, Codable, Equatable, Hashable, Sendable {
    case primary
    case secondary
    case destructive
}

public struct ActionCardMetadataItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let value: String

    public init(id: String? = nil, label: String, value: String) {
        self.id = id ?? "\(label)=\(value)"
        self.label = label
        self.value = value
    }
}

public struct ActionCardMediaItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String?
    public let url: URL?
    public let imageURL: URL?

    public init(id: String? = nil, label: String? = nil, url: URL? = nil, imageURL: URL? = nil) {
        self.id = id ?? (url?.absoluteString ?? imageURL?.absoluteString ?? UUID().uuidString)
        self.label = label
        self.url = url
        self.imageURL = imageURL
    }
}

public struct ActionCardEditableText: Equatable, Hashable, Sendable {
    public let label: String?
    public let value: String
    public let placeholder: String?

    public init(label: String? = nil, value: String, placeholder: String? = nil) {
        self.label = label
        self.value = value
        self.placeholder = placeholder
    }
}

public struct ActionCardAction: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let style: ActionCardButtonStyle
    public let collectsInput: Bool
    public let inputPlaceholder: String?

    public init(
        id: String,
        label: String,
        style: ActionCardButtonStyle = .secondary,
        collectsInput: Bool = false,
        inputPlaceholder: String? = nil
    ) {
        self.id = id
        self.label = label
        self.style = style
        self.collectsInput = collectsInput
        self.inputPlaceholder = inputPlaceholder
    }
}

/// Generic, harness-agnostic interactive UI card parsed from a fenced ```action-card JSON block.
public struct ActionCard: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let kind: ActionCardKind
    public let title: String
    public let subtitle: String?
    public let badge: String?
    public let body: String?
    public let metadata: [ActionCardMetadataItem]
    public let media: [ActionCardMediaItem]
    public let url: URL?
    public let editableText: ActionCardEditableText?
    public let actions: [ActionCardAction]

    public var browserURL: URL? {
        url ?? media.compactMap(\.url).first
    }

    public var browserDisplayHost: String? {
        guard let host = browserURL?.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public static let maxMetadataItems = 6
    public static let maxMediaItems = 4
    public static let maxActions = 6

    public init(
        id: String,
        kind: ActionCardKind = .approval,
        title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        body: String? = nil,
        metadata: [ActionCardMetadataItem] = [],
        media: [ActionCardMediaItem] = [],
        url: URL? = nil,
        editableText: ActionCardEditableText? = nil,
        actions: [ActionCardAction]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.body = body
        self.metadata = metadata
        self.media = media
        self.url = url
        self.editableText = editableText
        self.actions = actions ?? kind.defaultActions
    }

    public init?(jsonSource: String) {
        let trimmed = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // Kind
        let parsedKind: ActionCardKind
        if let rawKind = root["kind"] {
            guard let kindString = rawKind as? String,
                  let kind = ActionCardKind(rawValue: kindString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return nil
            }
            parsedKind = kind
        } else {
            parsedKind = .approval
        }

        // Title (required, non-empty)
        guard let rawTitle = root["title"] as? String,
              let title = Self.cleanSingleLine(rawTitle, maxLength: 160) else {
            return nil
        }

        // Card ID (validated when supplied; deterministic fallback hash if omitted)
        let cardID: String
        let explicitID = root["card_id"] ?? root["cardId"] ?? root["id"]
        if let explicitID, !(explicitID is NSNull) {
            guard let rawID = explicitID as? String else { return nil }
            let cleaned = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidCardID(cleaned) else { return nil }
            cardID = cleaned
        } else {
            cardID = Self.deterministicCardID(from: trimmed)
        }

        // Optional header & body strings
        if let rawSubtitle = root["subtitle"], !(rawSubtitle is NSNull), !(rawSubtitle is String) { return nil }
        if let rawBadge = root["badge"], !(rawBadge is NSNull), !(rawBadge is String) { return nil }
        if let rawBody = root["body"], !(rawBody is NSNull), !(rawBody is String) { return nil }

        let subtitle = (root["subtitle"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 160) }
        let badge = (root["badge"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 40) }
        let body = (root["body"] as? String).flatMap { Self.cleanMultiline($0, maxLength: 4000) }

        // Metadata (optional, max 6)
        var parsedMetadata: [ActionCardMetadataItem] = []
        if let rawMetadata = root["metadata"], !(rawMetadata is NSNull) {
            guard let array = rawMetadata as? [[String: Any]] else { return nil }
            for (index, item) in array.prefix(Self.maxMetadataItems).enumerated() {
                guard let rawLabel = item["label"] as? String,
                      let rawValue = item["value"] as? String,
                      let label = Self.cleanSingleLine(rawLabel, maxLength: 60),
                      let value = Self.cleanSingleLine(rawValue, maxLength: 160) else {
                    continue
                }
                parsedMetadata.append(ActionCardMetadataItem(id: "\(index)-\(label)", label: label, value: value))
            }
        }

        // Media (optional, max 4, strict http/https URL sanitization)
        var parsedMedia: [ActionCardMediaItem] = []
        if let rawMedia = root["media"], !(rawMedia is NSNull) {
            guard let array = rawMedia as? [[String: Any]] else { return nil }
            for (index, item) in array.prefix(Self.maxMediaItems).enumerated() {
                let url = (item["url"] as? String).flatMap(Self.validWebURL)
                let rawImage = (item["image_url"] as? String) ?? (item["imageUrl"] as? String)
                let imageURL = rawImage.flatMap(Self.validWebURL)
                guard url != nil || imageURL != nil else { continue }
                let label = (item["label"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 80) }
                parsedMedia.append(ActionCardMediaItem(
                    id: "\(index)-\(url?.absoluteString ?? imageURL?.absoluteString ?? "")",
                    label: label,
                    url: url,
                    imageURL: imageURL
                ))
            }
        }

        // Optional top-level URL (used for kind: "browser" cards)
        let rawTopURL = root["url"] ?? root["browser_url"] ?? root["browserUrl"]
        let parsedURL: URL?
        if let rawTopURL, !(rawTopURL is NSNull) {
            guard let urlString = rawTopURL as? String,
                  let valid = Self.validWebURL(urlString) else {
                return nil
            }
            parsedURL = valid
        } else {
            parsedURL = nil
        }

        // Editable text (optional)
        var parsedEditable: ActionCardEditableText?
        let rawEditableAny = root["editable_text"] ?? root["editableText"]
        if let rawEditableAny, !(rawEditableAny is NSNull) {
            guard let dict = rawEditableAny as? [String: Any],
                  let rawValue = dict["value"] as? String else {
                return nil
            }
            let cleanedValue = Self.cleanEditableValue(rawValue, maxLength: 4000)
            let label = (dict["label"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 80) }
            let placeholder = (dict["placeholder"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 120) }
            parsedEditable = ActionCardEditableText(label: label, value: cleanedValue, placeholder: placeholder)
        }

        // Actions (optional; infer defaults from kind when omitted)
        let parsedActions: [ActionCardAction]
        if let rawActions = root["actions"], !(rawActions is NSNull) {
            guard let array = rawActions as? [[String: Any]] else { return nil }
            var seenIDs = Set<String>()
            var built: [ActionCardAction] = []
            for entry in array.prefix(Self.maxActions) {
                guard let rawID = entry["id"] as? String,
                      let rawLabel = entry["label"] as? String,
                      let label = Self.cleanSingleLine(rawLabel, maxLength: 48) else {
                    return nil
                }
                let actionID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isValidActionID(actionID), seenIDs.insert(actionID).inserted else {
                    return nil
                }
                let style: ActionCardButtonStyle
                if let rawStyle = entry["style"], !(rawStyle is NSNull) {
                    guard let styleString = rawStyle as? String,
                          let parsedStyle = ActionCardButtonStyle(rawValue: styleString) else {
                        return nil
                    }
                    style = parsedStyle
                } else {
                    style = .secondary
                }
                let collectsRaw = entry["collects_input"] ?? entry["collectsInput"]
                let collectsInput: Bool
                if let collectsRaw, !(collectsRaw is NSNull) {
                    guard let boolValue = collectsRaw as? Bool else { return nil }
                    collectsInput = boolValue
                } else {
                    collectsInput = false
                }
                let placeholderRaw = (entry["input_placeholder"] as? String) ?? (entry["inputPlaceholder"] as? String)
                let placeholder = placeholderRaw.flatMap { Self.cleanSingleLine($0, maxLength: 120) }
                built.append(ActionCardAction(
                    id: actionID,
                    label: label,
                    style: style,
                    collectsInput: collectsInput,
                    inputPlaceholder: placeholder
                ))
            }
            parsedActions = built
        } else {
            parsedActions = parsedKind.defaultActions
        }

        self.id = cardID
        self.kind = parsedKind
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.body = body
        self.metadata = parsedMetadata
        self.media = parsedMedia
        self.url = parsedURL
        self.editableText = parsedEditable
        self.actions = parsedActions
    }

    public static func isValidCardID(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,63}/) != nil
    }

    public static func isValidActionID(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,47}/) != nil
    }

    public static func validWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains($0) }),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    private static func deterministicCardID(from source: String) -> String {
        let digest = SHA256.hash(data: Data(source.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "card_\(hex)"
    }

    private static func cleanSingleLine(_ raw: String, maxLength: Int) -> String? {
        let stripped = String(raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F || scalar == "\n" || scalar == "\r" || scalar == "\t"
        })
        let collapsed = stripped
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxLength))
    }

    private static func cleanMultiline(_ raw: String, maxLength: Int) -> String? {
        let normalized = cleanEditableValue(raw, maxLength: maxLength)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    private static func cleanEditableValue(_ raw: String, maxLength: Int) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let filtered = String(normalized.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F)
        })
        return String(filtered.prefix(maxLength))
    }
}

/// Structured user response sent when tapping a button on an inline `ActionCard`.
public struct ActionCardSubmission: Equatable, Hashable, Sendable {
    public static let prefix = "[Riptide action: "

    public let cardID: String
    public let actionID: String
    public let actionLabel: String
    public let submittedText: String?

    public init(cardID: String, actionID: String, actionLabel: String, submittedText: String? = nil) {
        self.cardID = cardID
        self.actionID = actionID
        self.actionLabel = actionLabel
        let cleaned = submittedText?
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.submittedText = cleaned?.isEmpty == true ? nil : cleaned
    }

    /// Formats an explicit UI action into an unambiguous structured follow-up message.
    public func formattedPrompt() -> String {
        let escapedLabel = Self.escapeLabel(actionLabel)
        let header = "\(Self.prefix)card=\(cardID) action=\(actionID) label=\"\(escapedLabel)\"]"
        if let submittedText, !submittedText.isEmpty {
            return "\(header)\n\n\(submittedText)"
        }
        return header
    }

    /// Concise human-readable summary for transcript pills and queued message rows.
    public var displaySummary: String {
        guard let submittedText, !submittedText.isEmpty else {
            return actionLabel
        }
        let firstLine = submittedText
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init) ?? submittedText
        return "\(actionLabel) · \(firstLine)"
    }

    /// Deterministically parse a leading `[Riptide action: card=<id> action=<id> label="<label>"]` line.
    public static func parse(_ rawText: String) -> ActionCardSubmission? {
        guard rawText.hasPrefix(prefix) else { return nil }
        let lineEnd = rawText.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) ?? rawText.endIndex
        let headerLine = rawText[..<lineEnd]
        guard headerLine.hasSuffix("]") else { return nil }

        let innerStart = headerLine.index(headerLine.startIndex, offsetBy: prefix.count)
        let innerEnd = headerLine.index(before: headerLine.endIndex)
        let inner = String(headerLine[innerStart..<innerEnd])

        guard let parsed = parseHeaderFields(inner) else { return nil }

        var remainder: String?
        if lineEnd < rawText.endIndex {
            let tailStart = rawText.index(after: lineEnd)
            let body = String(rawText[tailStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                remainder = body
            }
        }
        return ActionCardSubmission(
            cardID: parsed.cardID,
            actionID: parsed.actionID,
            actionLabel: parsed.label,
            submittedText: remainder
        )
    }

    /// Parses a raw user message that may also include a leading `[Riptide sender: <name>]` header.
    public static func parseAttributed(_ rawText: String) -> (sender: String?, submission: ActionCardSubmission)? {
        let attributed = SenderAttribution.parse(rawText)
        guard let submission = parse(attributed.body) else { return nil }
        return (attributed.sender, submission)
    }

    private static func escapeLabel(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized = String(singleLine.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
        return sanitized
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func parseHeaderFields(_ inner: String) -> (cardID: String, actionID: String, label: String)? {
        // Expected grammar: card=<cardID> action=<actionID> label="<escapedLabel>"
        guard inner.hasPrefix("card=") else { return nil }
        var index = inner.index(inner.startIndex, offsetBy: 5)

        guard let firstSpace = inner[index...].firstIndex(of: " ") else { return nil }
        let cardID = String(inner[index..<firstSpace])
        guard ActionCard.isValidCardID(cardID) else { return nil }

        index = inner.index(after: firstSpace)
        guard inner[index...].hasPrefix("action=") else { return nil }
        index = inner.index(index, offsetBy: 7)

        guard let secondSpace = inner[index...].firstIndex(of: " ") else { return nil }
        let actionID = String(inner[index..<secondSpace])
        guard ActionCard.isValidActionID(actionID) else { return nil }

        index = inner.index(after: secondSpace)
        guard inner[index...].hasPrefix("label=\"") else { return nil }
        index = inner.index(index, offsetBy: 7)

        var label = ""
        var escaping = false
        var closed = false
        while index < inner.endIndex {
            let ch = inner[index]
            index = inner.index(after: index)
            if escaping {
                guard ch == "\"" || ch == "\\" else { return nil }
                label.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else if ch == "\"" {
                closed = true
                break
            } else {
                label.append(ch)
            }
        }
        guard closed, !escaping, index == inner.endIndex else { return nil }
        let cleanedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedLabel.isEmpty else { return nil }
        return (cardID, actionID, cleanedLabel)
    }
}

/// Resolved state of an inline `ActionCard` computed from subsequent user turns in the transcript.
public struct ActionCardResolution: Equatable, Hashable, Sendable {
    public let cardID: String
    public let actionID: String
    public let actionLabel: String
    public let senderName: String?
    public let submittedText: String?

    public init(
        cardID: String,
        actionID: String,
        actionLabel: String,
        senderName: String? = nil,
        submittedText: String? = nil
    ) {
        self.cardID = cardID
        self.actionID = actionID
        self.actionLabel = actionLabel
        self.senderName = SenderAttribution.validName(senderName)
        let cleaned = submittedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.submittedText = cleaned?.isEmpty == true ? nil : cleaned
    }

    public var statusSummary: String {
        if let senderName {
            return "\(actionLabel) · \(senderName)"
        }
        return actionLabel
    }

    /// Scans chronological transcript entries and resolves each card by its first user action submission.
    public static func resolve(entries: [ChatEntry]) -> [String: ActionCardResolution] {
        let userMessages: [(sender: String?, text: String)] = entries.compactMap { entry in
            guard case .message(.user, let text) = entry.content else { return nil }
            return (entry.sender, text)
        }
        return resolve(messages: userMessages)
    }

    /// Harness-agnostic resolver over any ordered sequence of user messages (supports both pre-parsed
    /// `sender` fields and raw `[Riptide sender: ...]` wire-prefixed strings).
    public static func resolve(messages: [(sender: String?, text: String)]) -> [String: ActionCardResolution] {
        var resolved: [String: ActionCardResolution] = [:]
        for message in messages {
            let parsedSender = SenderAttribution.parse(message.text)
            let sender = SenderAttribution.validName(message.sender) ?? parsedSender.sender
            guard let submission = ActionCardSubmission.parse(parsedSender.body) else { continue }
            guard resolved[submission.cardID] == nil else { continue }
            resolved[submission.cardID] = ActionCardResolution(
                cardID: submission.cardID,
                actionID: submission.actionID,
                actionLabel: submission.actionLabel,
                senderName: sender,
                submittedText: submission.submittedText
            )
        }
        return resolved
    }
}

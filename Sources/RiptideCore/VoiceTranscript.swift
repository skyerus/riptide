import Foundation

public struct VoiceTranscriptLine: Codable, Equatable, Sendable {
    public let role: ChatRole
    public let text: String

    public init(role: ChatRole, text: String) {
        self.role = role
        self.text = text
    }
}

/// Keeps interim speech at its original position and replaces it when a final transcript arrives.
public struct VoiceTranscript: Sendable {
    private struct Segment: Sendable {
        var role: ChatRole
        var text: String
        var itemID: String?
        var final: Bool
    }

    private var segments: [Segment] = []

    public init() {}

    /// Live captions read the tail only, even on long calls.
    public var latestCaption: String? {
        segments.last?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var lines: [VoiceTranscriptLine] {
        segments.compactMap {
            let text = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : VoiceTranscriptLine(role: $0.role, text: text)
        }
    }

    public mutating func append(role: ChatRole, text: String, itemID: String? = nil, final: Bool) {
        guard !text.isEmpty else { return }
        let identified = itemID.flatMap { id in segments.lastIndex { $0.role == role && $0.itemID == id } }
        let pending = segments.lastIndex { $0.role == role && !$0.final && ($0.itemID == nil || itemID == nil) }
        let uninterrupted = pending == segments.indices.last ? pending : nil
        if let index = identified ?? (final ? pending : uninterrupted) {
            guard !segments[index].final else { return }
            if final { segments[index].text = String(text.prefix(16_000)) }
            else { segments[index].text += text.prefix(max(0, 16_000 - segments[index].text.count)) }
            segments[index].itemID = itemID ?? segments[index].itemID
            segments[index].final = final
        } else if segments.count < 1_000 {
            segments.append(Segment(role: role, text: String(text.prefix(16_000)), itemID: itemID, final: final))
        }
    }
}

extension VoiceTranscript {
    mutating func acceptHermesEvent(_ event: JSON) {
        guard let role = event["role"]?.string.flatMap(ChatRole.init(rawValue:)),
              let text = event["text"]?.string else { return }
        append(role: role, text: text, itemID: event["item_id"]?.string,
               final: event["final"] == .boolean(true))
    }

    public mutating func acceptHermesMedia(_ data: Data, listening: Bool) {
        guard let event = try? JSONDecoder().decode(JSON.self, from: data) else { return }
        switch event["type"]?.string {
        case "session.input_transcript.delta" where listening:
            if let text = event["delta"]?.string {
                append(role: .user, text: text, itemID: event["item_id"]?.string, final: false)
            }
        case "session.output_transcript.delta":
            if let text = event["delta"]?.string {
                append(role: .assistant, text: text, itemID: event["item_id"]?.string, final: false)
            }
        case "input_transcript.added" where listening, "output_transcript.added":
            if let text = event["item"]?["text"]?.string {
                append(role: event["type"] == "input_transcript.added" ? .user : .assistant,
                       text: text, itemID: event["item"]?["id"]?.string, final: true)
            }
        case "turn.done":
            if let turn = event["turn"], let role = turn["role"]?.string.flatMap(ChatRole.init(rawValue:)),
               role == .assistant || listening, let text = turn["transcript"]?.string {
                append(role: role, text: text, itemID: turn["id"]?.string, final: true)
            }
        default:
            break
        }
    }
}

/// Uses the subscription call's media events to keep its remote audio quiet until a chat reply arrives.
public struct VoiceReplyPlayback {
    public enum Change: Equatable { case play, stop, finish }

    private var replyStart: Int?
    private var replyText = ""
    private var playing = false
    private var transcript = VoiceTranscript()

    public init() {}

    public var latestCaption: String? {
        let partial = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        return partial.isEmpty ? transcript.latestCaption : partial
    }

    public var lines: [VoiceTranscriptLine] {
        let partial = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        return partial.isEmpty ? transcript.lines : transcript.lines + [.init(role: .assistant, text: partial)]
    }

    public mutating func accept(_ data: Data) -> Change? {
        guard let event = try? JSONDecoder().decode(JSON.self, from: data) else { return nil }
        let turn = event["turn"]
        switch event["type"]?.string {
        case "turn.created" where turn?["role"] == "user":
            transcript.append(role: .assistant, text: replyText, final: true)
            replyText = ""
            replyStart = nil
            playing = false
            return .stop
        case "session.context.appended":
            guard let offset = event["end_ms"]?.integer, offset >= 0 else { return nil }
            replyStart = replyStart ?? offset
            return nil
        case "turn.created" where turn?["role"] == "assistant":
            guard let replyStart, let start = turn?["start_ms"]?.integer, start >= replyStart else { return nil }
            return beginPlayback()
        case "output_transcript.added", "session.output_transcript.delta":
            let item = event["item"] ?? event
            let start = (event["start_ms"] ?? item["start_ms"])?.integer
            let end = (event["end_ms"] ?? item["end_ms"])?.integer
            guard let replyStart, start.map({ $0 >= replyStart }) ?? (end.map { $0 > replyStart } ?? false),
                  let text = (item["text"] ?? item["delta"])?.string else { return nil }
            replyText += text.prefix(max(0, 16_000 - replyText.count))
            return beginPlayback()
        case "turn.done" where turn?["role"] == "user":
            if let text = turn?["transcript"]?.string {
                transcript.append(role: .user, text: text, itemID: turn?["id"]?.string, final: true)
            }
            return nil
        case "turn.done" where turn?["role"] == "assistant":
            guard let replyStart, let end = turn?["end_ms"]?.integer, end > replyStart else { return nil }
            let text = turn?["start_ms"]?.integer.map { $0 >= replyStart } == true
                ? turn?["transcript"]?.string ?? replyText : replyText
            transcript.append(role: .assistant, text: text, itemID: turn?["id"]?.string, final: true)
            replyText = ""
            self.replyStart = nil
            playing = false
            return .finish
        default:
            return nil
        }
    }

    private mutating func beginPlayback() -> Change? {
        guard !playing else { return nil }
        playing = true
        return .play
    }
}

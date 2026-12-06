import Foundation

public struct ContextCompaction: Codable, Equatable, Identifiable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        case running(since: Date)
        case completed(elapsed: TimeInterval?)
        case failed(message: String?)
        case cancelled
    }

    public let id: String
    public let state: State

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    var isCompleted: Bool {
        if case .completed = state { return true }
        return false
    }

    init?(_ item: JSON, running: Bool, replaying: Bool = false, timestamp: JSON? = nil) {
        guard item["type"] == "contextCompaction",
              let id = item["id"]?.string, !id.isEmpty else { return nil }
        let start = Self.date(item["startedAtMs"]) ?? (running ? Self.date(timestamp) : nil)
        let end = Self.date(item["completedAtMs"]) ?? (running ? nil : Self.date(timestamp))
        self.id = id
        if running {
            state = .running(since: start ?? .now)
        } else if item["status"]?.string == "cancelled" {
            guard !replaying else { return nil }
            state = .cancelled
        } else if item["status"]?.string == "failed" {
            guard !replaying else { return nil }
            let message = item["error"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            state = .failed(message: message?.isEmpty == false ? message : nil)
        } else if !replaying, let start, let end, end >= start {
            state = .completed(elapsed: end.timeIntervalSince(start))
        } else {
            state = .completed(elapsed: nil)
        }
    }

    /// Standard ACP `compaction_update` emitted by Antigravity and other ACP agents
    /// during both automatic and manual context compaction.
    init?(acpCompactionUpdate update: JSON, replaying: Bool) {
        guard update["sessionUpdate"] == "compaction_update",
              let rawID = update["compactionId"]?.string ?? update["id"]?.string,
              !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let status = update["status"]?.string else { return nil }
        let meta = update["_meta"]
        let start = Self.date(meta?["startedAtMs"])
        let end = Self.date(meta?["completedAtMs"])
        id = rawID
        switch status {
        case "in_progress":
            guard !replaying else { return nil }
            state = .running(since: start ?? .now)
        case "completed":
            if !replaying, let start, let end, end >= start {
                state = .completed(elapsed: end.timeIntervalSince(start))
            } else {
                state = .completed(elapsed: nil)
            }
        case "failed":
            guard !replaying else { return nil }
            let message = update["error"]?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            state = .failed(message: message?.isEmpty == false ? message : nil)
        case "cancelled":
            guard !replaying else { return nil }
            state = .cancelled
        default:
            return nil
        }
    }

    /// Standard ACP `compaction_summary_chunk` streamed while compaction is in progress.
    init?(acpSummaryChunk update: JSON, replaying: Bool) {
        guard !replaying,
              update["sessionUpdate"] == "compaction_summary_chunk",
              let rawID = update["compactionId"]?.string ?? update["id"]?.string,
              !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        id = rawID
        state = .running(since: .now)
    }

    init?(historicalItem item: JSON, turnInProgress: Bool) {
        let startedOnly = Self.date(item["startedAtMs"]) != nil && Self.date(item["completedAtMs"]) == nil
        guard !startedOnly || turnInProgress else { return nil }
        self.init(item, running: startedOnly, replaying: true)
    }

    /// Older Hermes ACP history serialized this protocol item as one opaque record.
    init?(legacyRecord text: String) {
        let prefix = "[codex contextCompaction] "
        guard text.hasPrefix(prefix), text.utf8.count <= 1_600,
              let item = try? JSONDecoder().decode(JSON.self, from: Data(text.dropFirst(prefix.count).utf8)),
              case .object(let fields) = item,
              Set(fields.keys).isSubset(of: ["type", "id", "startedAtMs", "completedAtMs"]),
              ["startedAtMs", "completedAtMs"].allSatisfy({ key in
                  fields[key] == nil || fields[key] == .null || fields[key]?.integer != nil
              }) else { return nil }
        self.init(item, running: false, replaying: true)
    }

    func merging(_ update: Self) -> Self {
        switch (state, update.state) {
        case (.completed, .running), (.running, .running), (.completed, .completed(elapsed: nil)):
            self
        case (.running(let since), .completed(elapsed: nil)):
            Self(id: id, state: .completed(elapsed: max(0, Date.now.timeIntervalSince(since))))
        default:
            update
        }
    }

    private init(id: String, state: State) {
        self.id = id
        self.state = state
    }

    private static func date(_ value: JSON?) -> Date? {
        guard let milliseconds = value?.integer, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }
}

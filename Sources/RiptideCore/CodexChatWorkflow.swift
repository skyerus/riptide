import Foundation

public enum CodexCollaborationMode: String, Sendable {
    case standard = "default"
    case plan
}

struct CodexCollaborationPreset {
    let model: String?
    let effort: String?

    init(_ value: JSON) {
        model = value["model"]?.string
        effort = value["reasoning_effort"]?.string
    }

    func parameters(mode: CodexCollaborationMode, settings: CodexThreadSettings) -> JSON {
        [
            "mode": .string(mode.rawValue),
            "settings": [
                "model": .string(model ?? settings.model),
                "reasoning_effort": (effort ?? settings.effort).map(JSON.string) ?? .null,
                "developer_instructions": .null
            ]
        ]
    }
}

public struct CodexChatGoal: Equatable, Sendable {
    public enum Status: String, Sendable {
        case active, paused, blocked, usageLimited, budgetLimited, complete, unknown

        public var label: String {
            switch self {
            case .active: "Active"
            case .paused: "Paused"
            case .blocked: "Blocked"
            case .usageLimited: "Usage limit reached"
            case .budgetLimited: "Token budget reached"
            case .complete: "Complete"
            case .unknown: "Status unavailable"
            }
        }

        public var canResume: Bool {
            switch self {
            case .paused, .blocked, .usageLimited: true
            default: false
            }
        }
    }

    public let objective: String
    public let status: Status
    public let tokensUsed: Int?
    public let tokenBudget: Int?
    public let timeUsed: Duration?

    init?(_ value: JSON, threadID: String) {
        guard value["threadId"]?.string == threadID, let objective = value["objective"]?.string,
              !objective.isEmpty, let status = value["status"]?.string else { return nil }
        self.objective = objective
        self.status = Status(rawValue: status) ?? .unknown
        tokensUsed = value["tokensUsed"]?.integer
        tokenBudget = value["tokenBudget"]?.integer
        timeUsed = value["timeUsedSeconds"]?.integer.map { .seconds($0) }
    }
}

public enum CodexGoalAction: Sendable {
    case create(String)
    case pause
    case resume
    case clear
}

public enum CodexInlineReviewTarget: Sendable {
    case uncommittedChanges
    case baseBranch(String)
    case commit(String)
    case custom(String)

    var parameters: JSON {
        switch self {
        case .uncommittedChanges: ["type": "uncommittedChanges"]
        case .baseBranch(let branch): ["type": "baseBranch", "branch": .string(branch)]
        case .commit(let sha): ["type": "commit", "sha": .string(sha), "title": .null]
        case .custom(let instructions): ["type": "custom", "instructions": .string(instructions)]
        }
    }
}

public struct CodexRateLimit: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let durationMinutes: Int?
    public let usedPercent: Double
    public let resetsAt: Date?

    init?(bucketID: String, window: String, snapshot: JSON) {
        guard let data = snapshot[window] else { return nil }
        switch data["usedPercent"] {
        case .number(let percent): usedPercent = percent
        case .integer(let percent): usedPercent = Double(percent)
        default: return nil
        }
        guard usedPercent.isFinite, (0...100).contains(usedPercent) else { return nil }
        id = "\(bucketID):\(window)"
        name = snapshot["limitName"]?.string ?? (bucketID == "codex" ? "Codex" : bucketID)
        durationMinutes = data["windowDurationMins"]?.integer
        resetsAt = data["resetsAt"]?.integer.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

public struct CodexTurnArtifact: Identifiable, Sendable {
    public enum Kind: String, Sendable {
        case plan
        case reviewTarget = "enteredReviewMode"
        case reviewResult = "exitedReviewMode"
    }

    public let id: String
    public let kind: Kind
    public var text: String
    public var streaming: Bool

    init?(_ item: JSON, starting: Bool) {
        guard let id = item["id"]?.string, !id.isEmpty,
              let type = item["type"]?.string, let kind = Kind(rawValue: type) else { return nil }
        let text = item[kind == .plan ? "text" : "review"]?.string ?? ""
        guard !text.isEmpty || (kind == .plan && starting) else { return nil }
        self.init(id: id, kind: kind, text: text, streaming: kind == .plan && starting)
    }

    init(id: String, kind: Kind, text: String, streaming: Bool) {
        self.id = id
        self.kind = kind
        self.text = text
        self.streaming = streaming
    }
}

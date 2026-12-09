import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

// MARK: - ActivityKit Attributes (shared between Riptide app and RiptideWidgets)

#if canImport(ActivityKit) && os(iOS)
/// Wire-compatible with APNs Live Activity pushes (`content-state: { name, props }`),
/// matching T3 Code's LiveActivityAttributes schema.
public struct LiveActivityAttributes: ActivityAttributes {
    public var url: String?

    public struct ContentState: Codable, Hashable, Sendable {
        public var name: String
        public var props: String?

        public init(name: String, props: String?) {
            self.name = name
            self.props = props
        }
    }

    public init(url: String? = nil) {
        self.url = url
    }
}
#endif

// MARK: - Agent Activity Contract

public enum AgentActivityConstants {
    public static let activityName = "AgentActivity"
    public static let urlScheme = "riptide"
    public static let maxSummaryTextLength = 120
    public static let maxStatusTextLength = 40
    public static let maxDeepLinkLength = 512
    public static let maxActivityRows = 5
    public static let staleAfterSeconds: TimeInterval = 10 * 60
    public static let dismissAfterSeconds: TimeInterval = 5 * 60
    public static let runningRowTTLSeconds: TimeInterval = 2 * 60 * 60
    public static let waitingRowTTLSeconds: TimeInterval = 24 * 60 * 60
    public static let terminalDisplayTTLSeconds: TimeInterval = 15 * 60
}

public enum AgentActivityPhase: String, Codable, Hashable, Sendable, CaseIterable {
    case waitingForApproval = "waiting_for_approval"
    case waitingForInput = "waiting_for_input"
    case failed = "failed"
    case starting = "starting"
    case running = "running"
    case completed = "completed"
    case stale = "stale"

    public var isTerminal: Bool {
        self == .completed || self == .failed
    }

    public var needsAttention: Bool {
        self == .waitingForApproval || self == .waitingForInput
    }

    public var priority: Int {
        switch self {
        case .waitingForApproval, .waitingForInput: 0
        case .failed: 1
        case .running, .starting: 2
        case .completed, .stale: 3
        }
    }

    public var defaultStatus: String {
        switch self {
        case .waitingForApproval: "Approval"
        case .waitingForInput: "Input"
        case .failed: "Failed"
        case .starting: "Connecting"
        case .running: "Working"
        case .completed: "Done"
        case .stale: "Out of date"
        }
    }

    public static func priority(for rawPhase: String) -> Int {
        AgentActivityPhase(rawValue: rawPhase)?.priority ?? 3
    }
}

public struct AgentActivityRow: Codable, Hashable, Sendable, Identifiable {
    public var environmentId: String
    public var threadId: String
    public var projectTitle: String
    public var threadTitle: String
    public var modelTitle: String
    public var phase: String
    public var status: String
    public var updatedAt: String
    public var deepLink: String

    public var id: String { "\(environmentId):\(threadId):\(phase):\(status)" }

    public init(
        environmentId: String,
        threadId: String,
        projectTitle: String,
        threadTitle: String,
        modelTitle: String = "",
        phase: String,
        status: String,
        updatedAt: String,
        deepLink: String
    ) {
        self.environmentId = environmentId
        self.threadId = threadId
        self.projectTitle = projectTitle
        self.threadTitle = threadTitle
        self.modelTitle = modelTitle
        self.phase = phase
        self.status = status
        self.updatedAt = updatedAt
        self.deepLink = deepLink
    }

    public init(
        environmentId: String,
        threadId: String,
        projectTitle: String,
        threadTitle: String,
        modelTitle: String = "",
        phase: AgentActivityPhase,
        status: String? = nil,
        updatedAt: Date,
        deepLink: String? = nil
    ) {
        self.environmentId = environmentId
        self.threadId = threadId
        self.projectTitle = projectTitle
        self.threadTitle = threadTitle
        self.modelTitle = modelTitle
        self.phase = phase.rawValue
        self.status = status ?? phase.defaultStatus
        self.updatedAt = AgentActivityFormatting.iso8601(updatedAt)
        self.deepLink = deepLink ?? AgentActivityDeepLink.path(workspace: environmentId, chat: threadId)
    }
}

public struct AgentActivityText: Codable, Hashable, Sendable {
    public var outOfDate: String?
    public var failed: String?
    public var done: String?
    public var workFailed: String?
    public var workCompleted: String?
    public var statusOutOfDate: String?
    public var approval: String?
    public var input: String?
    public var noActiveAgents: String?
    public var activeAgents: [String: String]?
    public var active: [String: String]?
    public var needAttention: [String: String]?
    public var needYou: [String: String]?

    public init(
        outOfDate: String? = nil,
        failed: String? = nil,
        done: String? = nil,
        workFailed: String? = nil,
        workCompleted: String? = nil,
        statusOutOfDate: String? = nil,
        approval: String? = nil,
        input: String? = nil,
        noActiveAgents: String? = nil,
        activeAgents: [String: String]? = nil,
        active: [String: String]? = nil,
        needAttention: [String: String]? = nil,
        needYou: [String: String]? = nil
    ) {
        self.outOfDate = outOfDate
        self.failed = failed
        self.done = done
        self.workFailed = workFailed
        self.workCompleted = workCompleted
        self.statusOutOfDate = statusOutOfDate
        self.approval = approval
        self.input = input
        self.noActiveAgents = noActiveAgents
        self.activeAgents = activeAgents
        self.active = active
        self.needAttention = needAttention
        self.needYou = needYou
    }
}

public struct AgentActivityPayload: Codable, Hashable, Sendable {
    public var text: AgentActivityText?
    public var title: String?
    public var subtitle: String?
    public var activeCount: Int?
    public var updatedAt: String?
    public var activities: [AgentActivityRow]?

    public init(
        text: AgentActivityText? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        activeCount: Int? = nil,
        updatedAt: String? = nil,
        activities: [AgentActivityRow]? = nil
    ) {
        self.text = text
        self.title = title
        self.subtitle = subtitle
        self.activeCount = activeCount
        self.updatedAt = updatedAt
        self.activities = activities
    }

    public func encodedJSONString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(from raw: String?) -> AgentActivityPayload? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AgentActivityPayload.self, from: data)
    }
}

// MARK: - Deep Link Encoding & Parsing

public enum AgentActivityDeepLink {
    public static func path(workspace: String, chat: String) -> String {
        guard !workspace.isEmpty, !chat.isEmpty else { return "/" }
        var components = URLComponents()
        components.path = "/thread"
        components.queryItems = [
            URLQueryItem(name: "workspace", value: workspace),
            URLQueryItem(name: "chat", value: chat),
        ]
        return sanitizePath(components.string ?? "/")
    }

    public static func sanitizePath(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.hasPrefix("//") else { return "/" }
        return AgentActivityFormatting.truncate(trimmed, maxLength: AgentActivityConstants.maxDeepLinkLength)
    }

    public static func url(from path: String?, scheme: String = AgentActivityConstants.urlScheme) -> URL? {
        guard let path, path.hasPrefix("/"), !path.hasPrefix("//") else { return nil }
        let suffix = path.dropFirst()
        if suffix.isEmpty {
            return URL(string: "\(scheme)://threads")
        }
        return URL(string: "\(scheme)://\(suffix)")
    }

    public static func parse(_ url: URL, expectedScheme: String = AgentActivityConstants.urlScheme) -> WorkspaceChatID? {
        guard url.scheme?.lowercased() == expectedScheme.lowercased() else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let host = components.host?.lowercased() ?? ""
        guard host == "thread" else { return nil }
        let items = components.queryItems ?? []
        guard let workspace = items.first(where: { $0.name == "workspace" })?.value,
              let chat = items.first(where: { $0.name == "chat" })?.value,
              (1...200).contains(workspace.utf8.count),
              (1...300).contains(chat.utf8.count)
        else { return nil }
        return WorkspaceChatID(workspace: workspace, chat: chat)
    }
}

// MARK: - Formatting & Aggregation

public enum AgentActivityFormatting {
    public static func truncate(_ value: String, maxLength: Int) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxLength > 3, trimmed.count > maxLength else {
            return trimmed.count <= maxLength ? trimmed : String(trimmed.prefix(maxLength))
        }
        let prefix = String(trimmed.prefix(maxLength - 3)).trimmingCharacters(in: .whitespaces)
        return prefix + "..."
    }

    public static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func parseISO8601(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: string)
    }
}

public struct AgentActivityInput: Hashable, Sendable {
    public let chat: WorkspaceChatID
    public let agentName: String
    public let threadTitle: String
    public let modelTitle: String
    public let phase: AgentActivityPhase
    public let updatedAt: Date

    public init(
        chat: WorkspaceChatID,
        agentName: String,
        threadTitle: String,
        modelTitle: String = "",
        phase: AgentActivityPhase,
        updatedAt: Date
    ) {
        self.chat = chat
        self.agentName = agentName
        self.threadTitle = threadTitle
        self.modelTitle = modelTitle
        self.phase = phase
        self.updatedAt = updatedAt
    }
}

public enum AgentActivityAggregator {
    public static func isExpired(_ input: AgentActivityInput, now: Date) -> Bool {
        if input.updatedAt == .distantPast { return false }
        let ttl: TimeInterval
        switch input.phase {
        case .running, .starting:
            ttl = AgentActivityConstants.runningRowTTLSeconds
        default:
            ttl = AgentActivityConstants.waitingRowTTLSeconds
        }
        return now.timeIntervalSince(input.updatedAt) > ttl
    }

    public static func isRecentTerminal(_ input: AgentActivityInput, now: Date) -> Bool {
        guard input.phase.isTerminal else { return false }
        let age = now.timeIntervalSince(input.updatedAt)
        return age >= -5 && age <= AgentActivityConstants.terminalDisplayTTLSeconds
    }

    public static func sanitize(_ row: AgentActivityRow) -> AgentActivityRow {
        AgentActivityRow(
            environmentId: row.environmentId,
            threadId: row.threadId,
            projectTitle: AgentActivityFormatting.truncate(row.projectTitle, maxLength: AgentActivityConstants.maxSummaryTextLength),
            threadTitle: AgentActivityFormatting.truncate(row.threadTitle, maxLength: AgentActivityConstants.maxSummaryTextLength),
            modelTitle: AgentActivityFormatting.truncate(row.modelTitle, maxLength: AgentActivityConstants.maxSummaryTextLength),
            phase: row.phase,
            status: AgentActivityFormatting.truncate(row.status, maxLength: AgentActivityConstants.maxStatusTextLength),
            updatedAt: row.updatedAt,
            deepLink: AgentActivityDeepLink.sanitizePath(row.deepLink)
        )
    }

    public static func makePayload(
        states: [AgentActivityInput],
        terminalState: AgentActivityInput? = nil,
        now: Date = .now,
        appTitle: String = "Riptide"
    ) -> AgentActivityPayload? {
        let activeStates = states.filter { !$0.phase.isTerminal && !isExpired($0, now: now) }
        let recentTerminals = states
            .filter { isRecentTerminal($0, now: now) }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.threadTitle.localizedStandardCompare(rhs.threadTitle) == .orderedAscending
            }

        if activeStates.isEmpty {
            if let terminalState {
                let row = makeRow(from: terminalState, now: now)
                return AgentActivityPayload(
                    title: AgentActivityFormatting.truncate(appTitle, maxLength: AgentActivityConstants.maxSummaryTextLength),
                    subtitle: terminalState.phase == .failed ? "Agent work failed" : "Agent work completed",
                    activeCount: 0,
                    updatedAt: row.updatedAt,
                    activities: [row]
                )
            }
            guard let newest = recentTerminals.first else { return nil }
            let rows = Array(recentTerminals.prefix(AgentActivityConstants.maxActivityRows)).map { makeRow(from: $0, now: now) }
            return AgentActivityPayload(
                title: AgentActivityFormatting.truncate(appTitle, maxLength: AgentActivityConstants.maxSummaryTextLength),
                subtitle: newest.phase == .failed ? "Agent work failed" : "Agent work completed",
                activeCount: 0,
                updatedAt: AgentActivityFormatting.iso8601(newest.updatedAt == .distantPast ? now : newest.updatedAt),
                activities: rows
            )
        }

        let sortedActive = activeStates.sorted { lhs, rhs in
            if lhs.phase.priority != rhs.phase.priority {
                return lhs.phase.priority < rhs.phase.priority
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.agentName != rhs.agentName {
                return lhs.agentName.localizedStandardCompare(rhs.agentName) == .orderedAscending
            }
            return lhs.threadTitle.localizedStandardCompare(rhs.threadTitle) == .orderedAscending
        }

        var displayed = Array(sortedActive.prefix(AgentActivityConstants.maxActivityRows))
        if displayed.count < AgentActivityConstants.maxActivityRows {
            let activeChats = Set(displayed.map(\.chat))
            for terminal in recentTerminals where !activeChats.contains(terminal.chat) {
                displayed.append(terminal)
                if displayed.count == AgentActivityConstants.maxActivityRows { break }
            }
        }

        let latestDate = (activeStates + recentTerminals)
            .map { $0.updatedAt == .distantPast ? now : $0.updatedAt }
            .max() ?? now
        return AgentActivityPayload(
            title: AgentActivityFormatting.truncate(appTitle, maxLength: AgentActivityConstants.maxSummaryTextLength),
            subtitle: "Agent work in progress",
            activeCount: activeStates.count,
            updatedAt: AgentActivityFormatting.iso8601(latestDate),
            activities: displayed.map { makeRow(from: $0, now: now) }
        )
    }

    private static func makeRow(from input: AgentActivityInput, now: Date) -> AgentActivityRow {
        sanitize(AgentActivityRow(
            environmentId: input.chat.workspace,
            threadId: input.chat.chat,
            projectTitle: input.agentName,
            threadTitle: input.threadTitle,
            modelTitle: input.modelTitle,
            phase: input.phase,
            updatedAt: input.updatedAt == .distantPast ? now : input.updatedAt
        ))
    }
}

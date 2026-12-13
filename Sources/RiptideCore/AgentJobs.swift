import CryptoKit
import Foundation

public enum AgentJobStatus: String, Codable, Equatable, Hashable, Sendable {
    case active
    case paused
    case completed
    case removed
    case error

    public var label: String {
        switch self {
        case .active: "Active"
        case .paused: "Paused"
        case .completed: "Completed"
        case .removed: "Removed"
        case .error: "Attention"
        }
    }
}

public enum AgentJobScheduleKind: String, Codable, Equatable, Hashable, Sendable {
    case cron
    case interval
    case delay
    case once
}

/// Display-only interpretation. Scheduling and timezone rules remain owned by the agent.
private enum ScheduleText {
    static let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    static let months = ["", "January", "February", "March", "April", "May", "June", "July", "August",
                         "September", "October", "November", "December"]

    static func clock(_ hour: Int, _ minute: Int) -> String {
        "\(hour % 12 == 0 ? 12 : hour % 12):\(String(format: "%02d", minute)) \(hour < 12 ? "AM" : "PM")"
    }

    static func values(_ field: String, _ bounds: ClosedRange<Int>, names: [String] = []) -> [Int]? {
        func number(_ text: Substring) -> Int? {
            Int(text) ?? names.firstIndex { !$0.isEmpty && $0.prefix(3).lowercased() == text.lowercased() }
        }
        var result = Set<Int>()
        for item in field.split(separator: ",", omittingEmptySubsequences: false) {
            let stepParts = item.split(separator: "/", omittingEmptySubsequences: false)
            guard let span = stepParts.first, stepParts.count <= 2,
                  let step = stepParts.count == 2 ? Int(stepParts[1]) : 1, step > 0 else { return nil }
            var first = bounds.lowerBound
            var last = bounds.upperBound
            if span != "*" && span != "?" {
                let range = span.split(separator: "-", omittingEmptySubsequences: false)
                guard let start = range.first.flatMap(number), range.count <= 2 else { return nil }
                first = start
                if range.count == 2 {
                    guard let end = number(range[1]) else { return nil }
                    last = bounds == 0...7 && start > 0 && range[1].lowercased() == "sun" ? 7 : end
                } else if stepParts.count == 1 {
                    last = start
                }
            }
            guard bounds.contains(first), bounds.contains(last), first <= last else { return nil }
            result.formUnion(stride(from: first, through: last, by: min(step, bounds.count)))
        }
        return result.isEmpty ? nil : result.sorted()
    }

    static func ordinal(_ value: Int) -> String {
        let suffix = (11...13).contains(value) ? "th" : [1: "st", 2: "nd", 3: "rd"][value % 10] ?? "th"
        return "\(value)\(suffix)"
    }

    static func specialMonthDay(_ field: String) -> String? {
        if field == "L" { return "Last day" }
        if field == "LW" { return "Last weekday" }
        if field.hasSuffix("W"), let day = Int(field.dropLast()), (1...31).contains(day) {
            return "Weekday nearest the \(ordinal(day))"
        }
        return nil
    }

    static func specialWeekday(_ field: String) -> String? {
        guard let match = field.wholeMatch(of: /([A-Z]{3}|[0-7])(?:#([1-5])|L)/),
              let day = values(String(match.1), 0...7, names: days)?.first else { return nil }
        let position = match.2.flatMap { Int($0) }.map(ordinal) ?? "Last"
        return "\(position) \(days[day])"
    }

    static func cron(_ raw: String) -> String? {
        let fields = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count >= 5, fields.prefix(2).allSatisfy({ field in
            field.uppercased().allSatisfy { $0.isNumber || "*/?,-HR()".contains($0) }
        }) else { return nil }
        let monthDay = specialMonthDay(fields[2].uppercased())
        let weekday = specialWeekday(fields[4].uppercased())
        guard let minutes = values(fields[0], 0...59), let hours = values(fields[1], 0...23),
              let dates = values(monthDay == nil ? fields[2] : "*", 1...31), let selectedMonths = values(fields[3], 1...12, names: months),
              let weekdays = values(weekday == nil ? fields[4] : "*", 0...7, names: days) else { return "Custom schedule" }
        let suffix = fields.dropFirst(5).joined(separator: " ")
        guard suffix.isEmpty || suffix.hasPrefix("(") || suffix.hasPrefix("·") else { return "Custom schedule" }

        var calendarParts: [String] = []
        if !["*", "?"].contains(fields[2]) {
            let day = monthDay ?? dates.map(ordinal).joined(separator: ", ")
            calendarParts.append(day + (selectedMonths.count == 12 ? " of every month" : ""))
        }
        if let weekday {
            calendarParts.append(weekday + (selectedMonths.count == 12 ? " of every month" : ""))
        } else if !["*", "?"].contains(fields[4]) {
            switch Set(weekdays.map { $0 % 7 }).sorted() {
            case [1, 2, 3, 4, 5]: calendarParts.append("Weekdays")
            case [0, 6]: calendarParts.append("Weekends")
            case let indices: calendarParts.append("Every " + indices.map { days[$0] }.joined(separator: ", "))
            }
        }
        var calendar = calendarParts.joined(separator: " or ")
        if selectedMonths.count < 12 {
            calendar = (calendar.isEmpty ? "Every day" : calendar) + " in " + selectedMonths.map { months[$0] }.joined(separator: ", ")
        }
        let hourStep = fields[1].hasPrefix("*/") ? Int(fields[1].dropFirst(2)) : nil
        let uniformHours = hourStep.map { $0 > 0 && 24 % $0 == 0 } ?? false
        let rhythm: String
        if hours.count * minutes.count <= 6 && !uniformHours {
            let times = hours.flatMap { hour in minutes.map { clock(hour, $0) } }
            rhythm = (calendar.isEmpty ? "Every day" : calendar) + " at " + times.joined(separator: ", ")
        } else {
            var frequency: String
            var addHours = hours.count < 24
            if minutes.count == 60 {
                frequency = "Every minute"
            } else if minutes.count == 1 && (hours.count == 24 || uniformHours) {
                frequency = hours.count == 24 ? "Every hour" : "Every \(hourStep ?? 1) hours"
                if let minute = minutes.first, minute > 0 { frequency += " at \(minute) past the hour" }
                addHours = false
            } else if fields[0].hasPrefix("*/"), let step = Int(fields[0].dropFirst(2)), step > 0 && 60 % step == 0 {
                frequency = "Every \(step) minutes"
            } else {
                frequency = "At " + minutes.map(String.init).joined(separator: ", ") + " past the hour"
            }
            if addHours {
                if let start = hours.first, let end = hours.last, end > start, end - start + 1 == hours.count {
                    frequency += " from \(clock(start, 0)) through \(clock(end, 59))"
                } else {
                    frequency += " during the " + hours.map { clock($0, 0) }.joined(separator: ", ") + (hours.count == 1 ? " hour" : " hours")
                }
            }
            rhythm = calendar.isEmpty ? frequency : "\(frequency) · \(calendar)"
        }
        return suffix.isEmpty ? rhythm : "\(rhythm) \(suffix)"
    }

    static func summary(_ raw: String, kind: AgentJobScheduleKind, timezone: String?) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let result = cron(value) { return result }
        let lower = value.lowercased()
        let aliases = ["@hourly": "Every hour", "@daily": "Every day at midnight", "@midnight": "Every day at midnight",
                       "@weekly": "Every Sunday at midnight", "@monthly": "1st of every month at midnight",
                       "@yearly": "Every January 1 at midnight", "@annually": "Every January 1 at midnight", "@reboot": "At startup"]
        if lower.hasPrefix("@") { return aliases[lower] ?? "Custom schedule" }
        if let match = lower.wholeMatch(of: /(?:(every|once in|in)\s+)?(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w)/) {
            let count = String(match.2)
            let unit = ["s": "second", "m": "minute", "h": "hour", "d": "day", "w": "week"][String(match.3.prefix(1))]!
            let delay = match.1 == "in" || match.1 == "once in" || (match.1 == nil && kind != .interval)
            if count == "1" { return delay ? "Once in 1 \(unit)" : "Every \(unit)" }
            return (delay ? "Once in " : "Every ") + "\(count) \(unit)s"
        }
        let iso = value.replacingOccurrences(of: "Once · ", with: "")
        // An unzoned one-shot already expresses the wall time chosen by the agent.
        if let date = iso.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::\d{2}(?:\.\d+)?)?)?/),
           let month = Int(date.2), (1...12).contains(month), let day = Int(date.3), (1...31).contains(day) {
            let label = "Once on \(months[month]) \(day), \(date.1)"
            if let hour = date.4.flatMap({ Int($0) }), let minute = date.5.flatMap({ Int($0) }),
               (0...23).contains(hour), (0...59).contains(minute) {
                return "\(label) at \(clock(hour, minute))"
            }
            return label
        }
        let timestamp = iso.replacing(/(T\d{2}:\d{2})(Z|[+-]\d{2}:?\d{2})$/) { "\($0.1):00\($0.2)" }
        if let date = AgentJob.parseDate(timestamp) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timezone.flatMap(TimeZone.init(identifier:)) ?? .current
            formatter.dateFormat = "MMM d, yyyy 'at' h:mm a"
            return "Once on " + formatter.string(from: date)
        }
        if let match = value.firstMatch(of: /\b([01]?\d|2[0-3]):([0-5]\d)\b/),
           !lower.contains(" am"), !lower.contains(" pm"),
           let hour = Int(match.1), let minute = Int(match.2) {
            return value.replacingCharacters(in: match.range, with: clock(hour, minute))
                .replacingOccurrences(of: "Daily at ", with: "Every day at ")
        }
        return value.isEmpty ? "Scheduled" : value
    }
}

public struct AgentJobSchedule: Codable, Equatable, Hashable, Sendable {
    public let kind: AgentJobScheduleKind
    public let display: String
    public let expr: String?
    public let timezone: String?

    public init(kind: AgentJobScheduleKind = .cron, display: String, expr: String? = nil, timezone: String? = nil) {
        self.kind = kind
        self.display = display
        self.expr = expr
        self.timezone = timezone
    }

    init?(wire: JSON) {
        if let raw = wire.string {
            self.init(display: raw, expr: raw)
            return
        }
        guard case .object = wire else { return nil }
        let kindRaw = wire["kind"]?.string?.lowercased() ?? "cron"
        let kind = AgentJobScheduleKind(rawValue: kindRaw) ?? .cron
        let expr = wire["expr"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayRaw = wire["display"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = (displayRaw?.isEmpty == false ? displayRaw : nil)
            ?? (expr?.isEmpty == false ? expr : nil)
            ?? "Scheduled"
        let tzRaw = wire["timezone"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tz = tzRaw?.isEmpty == false ? tzRaw : nil
        self.init(
            kind: kind,
            display: display,
            expr: expr?.isEmpty == false ? expr : nil,
            timezone: tz
        )
    }

    public var humanReadableSummary: String {
        if let expr, !expr.isEmpty, expr != display {
            let summary = ScheduleText.summary(expr, kind: kind, timezone: timezone)
            if summary != "Custom schedule", summary != expr || display == "Scheduled" { return summary }
        }
        return ScheduleText.summary(display, kind: kind, timezone: timezone)
    }

    public var displayWithTimezone: String {
        let summary = humanReadableSummary
        guard let timezone, !timezone.isEmpty else { return summary }
        let city = Self.shortTimezone(timezone)
        guard !summary.localizedCaseInsensitiveContains(timezone), !summary.hasSuffix(" · \(city)") else { return summary }
        return "\(summary) · \(city)"
    }

    private static func shortTimezone(_ raw: String) -> String {
        if raw.uppercased() == "UTC" || raw.uppercased() == "GMT" { return raw.uppercased() }
        if let city = raw.split(separator: "/").last {
            return city.replacingOccurrences(of: "_", with: " ")
        }
        return raw
    }
}

public struct AgentJob: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let prompt: String?
    public let schedule: AgentJobSchedule
    public let status: AgentJobStatus
    public let enabled: Bool
    public let nextRunAt: Date?
    public let lastRunAt: Date?
    public let createdAt: Date?
    public let lastStatus: String?
    public let lastError: String?
    public let lastOutputPreview: String?
    public let deliver: String?
    public let deliverRaw: String?
    public let skills: [String]
    public let model: String?
    public let provider: String?
    public let script: String?
    public let noAgent: Bool
    public let repeatTimes: Int?
    public let repeatCompleted: Int?
    public let workdir: String?

    public init(
        id: String,
        name: String,
        prompt: String? = nil,
        schedule: AgentJobSchedule,
        status: AgentJobStatus = .active,
        enabled: Bool = true,
        nextRunAt: Date? = nil,
        lastRunAt: Date? = nil,
        createdAt: Date? = nil,
        lastStatus: String? = nil,
        lastError: String? = nil,
        lastOutputPreview: String? = nil,
        deliver: String? = nil,
        deliverRaw: String? = nil,
        skills: [String] = [],
        model: String? = nil,
        provider: String? = nil,
        script: String? = nil,
        noAgent: Bool = false,
        repeatTimes: Int? = nil,
        repeatCompleted: Int? = nil,
        workdir: String? = nil
    ) {
        self.id = id
        self.name = name
        self.prompt = prompt
        self.schedule = schedule
        self.status = status
        self.enabled = enabled
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.createdAt = createdAt
        self.lastStatus = lastStatus
        self.lastError = lastError
        self.lastOutputPreview = lastOutputPreview
        self.deliver = deliver
        self.deliverRaw = deliverRaw
        self.skills = skills
        self.model = model
        self.provider = provider
        self.script = script
        self.noAgent = noAgent
        self.repeatTimes = repeatTimes
        self.repeatCompleted = repeatCompleted
        self.workdir = workdir
    }

    init?(wire: JSON) {
        guard case .object = wire,
              let id = wire["id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty,
              let name = wire["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              let rawSchedule = wire["schedule"],
              let schedule = AgentJobSchedule(wire: rawSchedule) else {
            return nil
        }
        let status = wire["status"]?.string.flatMap(AgentJobStatus.init(rawValue:)) ?? .active
        let enabled = wire["enabled"]?.bool ?? (status == .active)
        let skills = wire["skills"]?.array?.compactMap { $0.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        self.init(
            id: id,
            name: name,
            prompt: wire["prompt"]?.string,
            schedule: schedule,
            status: status,
            enabled: enabled,
            nextRunAt: Self.parseDate(wire["nextRunAt"]?.string),
            lastRunAt: Self.parseDate(wire["lastRunAt"]?.string),
            createdAt: Self.parseDate(wire["createdAt"]?.string),
            lastStatus: wire["lastStatus"]?.string,
            lastError: wire["lastError"]?.string,
            lastOutputPreview: wire["lastOutputPreview"]?.string,
            deliver: wire["deliver"]?.string,
            deliverRaw: wire["deliverRaw"]?.string,
            skills: skills,
            model: wire["model"]?.string,
            provider: wire["provider"]?.string,
            script: wire["script"]?.string,
            noAgent: wire["noAgent"]?.bool ?? false,
            repeatTimes: wire["repeatTimes"]?.integer,
            repeatCompleted: wire["repeatCompleted"]?.integer,
            workdir: wire["workdir"]?.string
        )
    }

    public var isPaused: Bool { status == .paused || !enabled }

    public var hasLastRunFailure: Bool {
        if status == .error { return true }
        guard let lower = lastStatus?.lowercased() else { return false }
        return lower == "error" || lower == "failed" || lower == "timeout"
    }

    public var editDraftPrompt: String {
        "Edit the scheduled job \"\(name)\" (ID `\(id)`): "
    }

    public static func parseDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}

public enum AgentJobMutationAction: String, Codable, Equatable, Hashable, Sendable {
    case pause
    case resume
    case delete
    case run
}

public struct AgentJobChangeField: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let field: String
    public let before: String
    public let after: String

    public init(id: String? = nil, field: String, before: String, after: String) {
        self.id = id ?? "\(field)|\(before)|\(after)"
        self.field = field
        self.before = before
        self.after = after
    }

    public var isSchedule: Bool { ["schedule", "cron", "schedule expression"].contains(field.lowercased()) }
    public var beforeSummary: String { isSchedule ? AgentJobSchedule(display: before).humanReadableSummary : before }
    public var afterSummary: String { isSchedule ? AgentJobSchedule(display: after).humanReadableSummary : after }

    init?(wire: JSON) {
        guard let field = wire["field"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !field.isEmpty,
              let before = wire["before"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !before.isEmpty,
              let after = wire["after"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !after.isEmpty else {
            return nil
        }
        self.init(field: field, before: before, after: after)
    }
}

public enum AgentJobChangeEventKind: String, Codable, Equatable, Hashable, Sendable {
    case created
    case updated
    case paused
    case resumed
    case removed
    case triggered

    public var badgeLabel: String {
        switch self {
        case .created: "Created"
        case .updated: "Edited"
        case .paused: "Paused"
        case .resumed: "Resumed"
        case .removed: "Removed"
        case .triggered: "Triggered"
        }
    }
}

public struct AgentJobChangeEvent: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let event: AgentJobChangeEventKind
    public let job: AgentJob
    public let changes: [AgentJobChangeField]

    public init(id: String? = nil, event: AgentJobChangeEventKind, job: AgentJob, changes: [AgentJobChangeField] = []) {
        self.id = id ?? "\(job.id)-\(event.rawValue)-\(changes.count)"
        self.event = event
        self.job = job
        self.changes = changes
    }

    init?(wire: JSON) {
        guard let rawEvent = wire["event"]?.string,
              let event = AgentJobChangeEventKind(rawValue: rawEvent),
              let rawJob = wire["job"],
              let job = AgentJob(wire: rawJob) else {
            return nil
        }
        let changes = wire["changes"]?.array?.compactMap(AgentJobChangeField.init(wire:)) ?? []
        self.init(event: event, job: job, changes: changes)
    }

    public func asJobCard() -> JobCard {
        let nextRunLabel: String? = job.nextRunAt.map {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.string(from: $0)
        }
        return JobCard(
            id: "live-\(job.id)-\(event.rawValue)-\(UUID().uuidString.prefix(6))",
            jobID: job.id,
            action: event,
            name: job.name,
            schedule: job.schedule.display,
            cron: job.schedule.expr,
            timezone: job.schedule.timezone,
            status: event == .removed ? .removed : job.status,
            prompt: job.prompt,
            nextRun: nextRunLabel,
            deliver: job.deliver,
            skills: job.skills,
            model: job.model,
            changes: changes
        )
    }
}

public struct AgentJobsSnapshot: Equatable, Sendable {
    public let runtime: String?
    public let checkedAt: Date
    public let canMutate: Bool
    public let canRunNow: Bool
    public let jobs: [AgentJob]
    public let supported: Bool
    public let unavailableMessage: String?

    public init(
        runtime: String? = nil,
        checkedAt: Date = .now,
        canMutate: Bool = true,
        canRunNow: Bool = false,
        jobs: [AgentJob] = [],
        supported: Bool = true,
        unavailableMessage: String? = nil
    ) {
        self.runtime = runtime
        self.checkedAt = checkedAt
        self.canMutate = canMutate
        self.canRunNow = canRunNow
        self.jobs = jobs
        self.supported = supported
        self.unavailableMessage = unavailableMessage
    }

    init?(wire: JSON) {
        guard case .object = wire,
              let rawJobs = wire["jobs"]?.array else {
            return nil
        }
        let parsedJobs = rawJobs.compactMap(AgentJob.init(wire:))
        let checkedAt = AgentJob.parseDate(wire["checkedAt"]?.string) ?? .now
        self.init(
            runtime: wire["runtime"]?.string,
            checkedAt: checkedAt,
            canMutate: wire["canMutate"]?.bool ?? true,
            canRunNow: wire["canRunNow"]?.bool ?? false,
            jobs: parsedJobs,
            supported: true,
            unavailableMessage: nil
        )
    }

    public static func unsupported(_ message: String = "This agent does not report scheduled jobs.") -> AgentJobsSnapshot {
        AgentJobsSnapshot(
            runtime: nil,
            checkedAt: .now,
            canMutate: false,
            canRunNow: false,
            jobs: [],
            supported: false,
            unavailableMessage: message
        )
    }

    public var activeCount: Int {
        jobs.count { !$0.isPaused && $0.status != .completed && $0.status != .removed }
    }
}

/// Inline scheduled job card parsed from a fenced ```job-card JSON block or emitted by live host diffs.
public struct JobCard: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let jobID: String
    public let action: AgentJobChangeEventKind
    public let name: String
    public let schedule: String
    public let cron: String?
    public let timezone: String?
    public let status: AgentJobStatus
    public let prompt: String?
    public let nextRun: String?
    public let deliver: String?
    public let skills: [String]
    public let model: String?
    public let changes: [AgentJobChangeField]
    public let note: String?

    public init(
        id: String,
        jobID: String,
        action: AgentJobChangeEventKind = .created,
        name: String,
        schedule: String,
        cron: String? = nil,
        timezone: String? = nil,
        status: AgentJobStatus = .active,
        prompt: String? = nil,
        nextRun: String? = nil,
        deliver: String? = nil,
        skills: [String] = [],
        model: String? = nil,
        changes: [AgentJobChangeField] = [],
        note: String? = nil
    ) {
        self.id = id
        self.jobID = jobID
        self.action = action
        self.name = name
        self.schedule = schedule
        self.cron = cron
        self.timezone = timezone
        self.status = status
        self.prompt = prompt
        self.nextRun = nextRun
        self.deliver = deliver
        self.skills = skills
        self.model = model
        self.changes = changes
        self.note = note
    }

    public init?(jsonSource: String) {
        let trimmed = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let rawName = root["name"] as? String,
              let name = Self.cleanLine(rawName, maxLength: 160),
              let rawSchedule = root["schedule"] as? String,
              let schedule = Self.cleanLine(rawSchedule, maxLength: 160) else {
            return nil
        }

        let action: AgentJobChangeEventKind
        if let rawAction = root["action"] as? String,
           let parsed = AgentJobChangeEventKind(rawValue: rawAction.trimmingCharacters(in: .whitespacesAndNewlines)) {
            action = parsed
        } else if root["action"] == nil || root["action"] is NSNull {
            action = .created
        } else {
            return nil
        }

        let rawJobID = (root["job_id"] as? String) ?? (root["jobId"] as? String) ?? (root["id"] as? String)
        let jobID: String
        if let rawJobID, let cleaned = Self.cleanLine(rawJobID, maxLength: 128) {
            jobID = cleaned
        } else {
            jobID = Self.deterministicID(from: trimmed)
        }

        let status: AgentJobStatus
        if let rawStatus = root["status"] as? String,
           let parsed = AgentJobStatus(rawValue: rawStatus.trimmingCharacters(in: .whitespacesAndNewlines)) {
            status = parsed
        } else {
            switch action {
            case .paused: status = .paused
            case .removed: status = .removed
            default: status = .active
            }
        }

        let cron = (root["cron"] as? String).flatMap { Self.cleanLine($0, maxLength: 120) }
        let timezone = ((root["timezone"] as? String) ?? (root["tz"] as? String)).flatMap { Self.cleanLine($0, maxLength: 80) }
        let prompt = (root["prompt"] as? String).flatMap { Self.cleanMultiline($0, maxLength: 4000) }
        let nextRun = ((root["next_run"] as? String) ?? (root["nextRun"] as? String) ?? (root["nextRunAt"] as? String))
            .flatMap { Self.cleanLine($0, maxLength: 80) }
        let deliver = (root["deliver"] as? String).flatMap { Self.cleanLine($0, maxLength: 100) }
        let model = (root["model"] as? String).flatMap { Self.cleanLine($0, maxLength: 120) }
        let note = (root["note"] as? String).flatMap { Self.cleanLine($0, maxLength: 280) }

        var skills: [String] = []
        if let rawSkills = root["skills"] as? [Any] {
            for item in rawSkills.prefix(8) {
                if let str = item as? String, let cleaned = Self.cleanLine(str, maxLength: 80) {
                    skills.append(cleaned)
                }
            }
        }

        var changes: [AgentJobChangeField] = []
        if let rawChanges = root["changes"] as? [[String: Any]] {
            for (idx, item) in rawChanges.prefix(8).enumerated() {
                guard let field = (item["field"] as? String).flatMap({ Self.cleanLine($0, maxLength: 60) }),
                      let before = (item["before"] as? String).flatMap({ Self.cleanLine($0, maxLength: 240) }),
                      let after = (item["after"] as? String).flatMap({ Self.cleanLine($0, maxLength: 240) }) else {
                    continue
                }
                changes.append(AgentJobChangeField(id: "\(idx)-\(field)", field: field, before: before, after: after))
            }
        }

        let cardID = "\(jobID)-\(Self.deterministicID(from: trimmed))"
        self.init(
            id: cardID,
            jobID: jobID,
            action: action,
            name: name,
            schedule: schedule,
            cron: cron,
            timezone: timezone,
            status: status,
            prompt: prompt,
            nextRun: nextRun,
            deliver: deliver,
            skills: skills,
            model: model,
            changes: changes,
            note: note
        )
    }

    private var jobSchedule: AgentJobSchedule {
        AgentJobSchedule(display: schedule, expr: cron, timezone: timezone)
    }

    public var humanScheduleSummary: String { jobSchedule.humanReadableSummary }
    public var scheduleWithTimezone: String { jobSchedule.displayWithTimezone }

    public var nextRunDate: Date? {
        AgentJob.parseDate(nextRun)
    }

    private static func deterministicID(from source: String) -> String {
        let digest = SHA256.hash(data: Data(source.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "job_\(hex)"
    }

    private static func cleanLine(_ raw: String, maxLength: Int) -> String? {
        let stripped = String(raw.unicodeScalars.filter {
            $0.value >= 0x20 && $0.value != 0x7F || $0 == "\n" || $0 == "\r" || $0 == "\t"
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
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let filtered = String(normalized.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filtered.isEmpty else { return nil }
        return String(filtered.prefix(maxLength))
    }
}

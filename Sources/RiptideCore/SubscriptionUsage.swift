import Foundation

/// Harness- and agent-agnostic subscription/rate-limit usage snapshot for one executor.
/// Mirrors T3 Code's per-provider `ServerProviderUsageLimits` / `ServerProviderUsageWindow` contract
/// so Codex, Antigravity, Claude, Hermes, and generic ACP hosts share one structured payload.
public struct SubscriptionUsageSnapshot: Equatable, Sendable {
    public enum UnavailableReason: String, Codable, Sendable {
        case unsupported
        case probeFailed
    }

    public struct Window: Identifiable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable, CaseIterable {
            case session
            case weekly
            case monthly
            case other

            public var sortOrder: Int {
                switch self {
                case .session: 0
                case .weekly: 1
                case .monthly: 2
                case .other: 3
                }
            }

            public var defaultLabel: String {
                switch self {
                case .session: "Session"
                case .weekly: "Weekly"
                case .monthly: "Monthly"
                case .other: "Usage"
                }
            }
        }

        public let id: String
        public let kind: Kind
        public let label: String
        public let group: String?
        public let usedPercent: Double
        public let resetsAt: Date?
        public let windowDurationMinutes: Int?
        public let modelIDs: [String]

        public var remainingPercent: Double {
            max(0, min(100, 100 - usedPercent))
        }

        public var remainingFraction: Double {
            remainingPercent / 100
        }

        public var usedFraction: Double {
            max(0, min(1, usedPercent / 100))
        }

        public init(id: String, kind: Kind, label: String, group: String? = nil,
                    usedPercent: Double, resetsAt: Date? = nil,
                    windowDurationMinutes: Int? = nil, modelIDs: [String] = []) {
            self.id = id
            self.kind = kind
            self.label = label
            self.group = group
            self.usedPercent = usedPercent.isFinite ? max(0, min(100, usedPercent)) : 0
            self.resetsAt = resetsAt
            self.windowDurationMinutes = windowDurationMinutes.flatMap { $0 > 0 ? $0 : nil }
            self.modelIDs = modelIDs
        }

        public func applies(toModel modelID: String?) -> Bool {
            guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, !modelIDs.isEmpty else { return false }
            let target = Self.normalizedModel(raw)
            return modelIDs.contains { candidate in
                let normalized = Self.normalizedModel(candidate)
                return normalized == target
                    || target.hasPrefix(normalized + "-")
                    || normalized.hasPrefix(target + "-")
            }
        }

        private static func normalizedModel(_ value: String) -> String {
            var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let suffix = trimmed.split(separator: ":").last, trimmed.contains(":") {
                trimmed = String(suffix)
            }
            let parts = trimmed.split { !($0.isLetter || $0.isNumber || $0 == ".") }
            return parts.joined(separator: "-")
        }

        init?(wire value: JSON) {
            guard let id = value["id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else { return nil }
            let rawUsed: Double?
            if let used = Self.percent(value["usedPercent"]) {
                rawUsed = used
            } else if let remaining = Self.percent(value["remainingPercent"]) {
                rawUsed = 100 - remaining
            } else if let fraction = Self.double(value["remainingFraction"]),
                      fraction.isFinite, (0...1).contains(fraction) {
                rawUsed = (1 - fraction) * 100
            } else {
                rawUsed = nil
            }
            guard let usedPercent = rawUsed, usedPercent.isFinite, (0...100).contains(usedPercent) else { return nil }
            let duration = value["windowDurationMins"]?.integer ?? value["windowDurationMinutes"]?.integer
            let kind = value["kind"]?.string.flatMap(Kind.init(rawValue:)) ?? Self.inferredKind(durationMinutes: duration)
            let label = value["label"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let group = value["group"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let models = (value["modelIds"]?.array ?? value["modelIDs"]?.array ?? [])
                .compactMap(\.string)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            self.init(
                id: id,
                kind: kind,
                label: (label?.isEmpty == false ? label : nil) ?? kind.defaultLabel,
                group: group?.isEmpty == false ? group : nil,
                usedPercent: usedPercent,
                resetsAt: Self.parseDate(value["resetsAt"]),
                windowDurationMinutes: duration,
                modelIDs: models
            )
        }

        private static func inferredKind(durationMinutes: Int?) -> Kind {
            guard let durationMinutes, durationMinutes > 0 else { return .other }
            if durationMinutes >= 43_200 { return .monthly }
            if durationMinutes >= 10_080 { return .weekly }
            return .session
        }

        private static func percent(_ value: JSON?) -> Double? {
            guard let number = double(value), number.isFinite, (0...100).contains(number) else { return nil }
            return number
        }

        private static func double(_ value: JSON?) -> Double? {
            switch value {
            case .number(let n): n
            case .integer(let i): Double(i)
            default: nil
            }
        }

        static func parseDate(_ value: JSON?) -> Date? {
            switch value {
            case .integer(let seconds) where seconds > 0:
                return Date(timeIntervalSince1970: TimeInterval(seconds))
            case .number(let seconds) where seconds.isFinite && seconds > 0:
                return Date(timeIntervalSince1970: seconds)
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if let date = fractionalISO8601.date(from: trimmed), date.timeIntervalSince1970 > 0 { return date }
                if let date = standardISO8601.date(from: trimmed), date.timeIntervalSince1970 > 0 { return date }
                return nil
            default:
                return nil
            }
        }

        private nonisolated(unsafe) static let fractionalISO8601: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()

        private nonisolated(unsafe) static let standardISO8601: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
    }

    public let providerName: String?
    public let planLabel: String?
    public let checkedAt: Date
    public let windows: [Window]
    public let unavailableReason: UnavailableReason?
    public let unavailableMessage: String?

    public var isAvailable: Bool {
        unavailableReason == nil && !windows.isEmpty
    }

    public init(providerName: String? = nil, planLabel: String? = nil, checkedAt: Date = .now,
                windows: [Window], unavailableReason: UnavailableReason? = nil,
                unavailableMessage: String? = nil) {
        self.providerName = providerName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.planLabel = planLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.checkedAt = checkedAt
        self.windows = Self.sorted(windows)
        self.unavailableReason = unavailableReason
        self.unavailableMessage = unavailableMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    public static func unavailable(providerName: String? = nil, reason: UnavailableReason,
                                   message: String? = nil, checkedAt: Date = .now) -> Self {
        Self(providerName: providerName, checkedAt: checkedAt, windows: [],
             unavailableReason: reason, unavailableMessage: message)
    }

    /// Returns windows matching the active model first, then remaining windows, preserving order.
    public func orderedWindows(forModel modelID: String?) -> [Window] {
        guard let modelID, !modelID.isEmpty else { return windows }
        let matching = windows.filter { $0.applies(toModel: modelID) }
        guard !matching.isEmpty else { return windows }
        let matchingIDs = Set(matching.map(\.id))
        return matching + windows.filter { !matchingIDs.contains($0.id) }
    }

    /// The tightest (lowest remaining %) window, preferring windows that scope to `modelID` when present.
    public func primaryConstraint(forModel modelID: String? = nil) -> Window? {
        guard !windows.isEmpty else { return nil }
        let scoped = modelID.flatMap { id -> [Window]? in
            let matching = windows.filter { $0.applies(toModel: id) }
            return matching.isEmpty ? nil : matching
        } ?? windows
        return scoped.min { lhs, rhs in
            if lhs.remainingPercent != rhs.remainingPercent {
                return lhs.remainingPercent < rhs.remainingPercent
            }
            return lhs.kind.sortOrder < rhs.kind.sortOrder
        }
    }

    init?(wire value: JSON) {
        guard value.isObject else { return nil }
        let providerName = value["providerName"]?.string
        let planLabel = value["planLabel"]?.string ?? value["plan"]?.string
        let checkedAt = Window.parseDate(value["checkedAt"]) ?? .now
        let windows = (value["windows"]?.array ?? []).compactMap(Window.init(wire:))
        let unavailable = value["unavailable"]
        let reason = unavailable?["reason"]?.string.flatMap(UnavailableReason.init(rawValue:))
        let message = unavailable?["message"]?.string
        guard !windows.isEmpty || reason != nil else { return nil }
        self.init(
            providerName: providerName,
            planLabel: planLabel,
            checkedAt: checkedAt,
            windows: windows,
            unavailableReason: reason,
            unavailableMessage: message
        )
    }

    public init(codexRateLimits limits: [CodexRateLimit], planLabel: String? = nil, checkedAt: Date = .now) {
        let multiBucket = Set(limits.map(\.name)).count > 1
        let windows: [Window] = limits.map { limit in
            let kind: Window.Kind = if let mins = limit.durationMinutes {
                mins >= 43_200 ? .monthly : mins >= 10_080 ? .weekly : .session
            } else {
                limit.id.hasSuffix(":secondary") ? .weekly : .session
            }
            let baseLabel = kind.defaultLabel
            let label = multiBucket ? "\(limit.name) · \(baseLabel)" : baseLabel
            return Window(
                id: limit.id,
                kind: kind,
                label: label,
                group: multiBucket ? limit.name : nil,
                usedPercent: limit.usedPercent,
                resetsAt: limit.resetsAt,
                windowDurationMinutes: limit.durationMinutes
            )
        }
        self.init(
            providerName: "Codex",
            planLabel: planLabel,
            checkedAt: checkedAt,
            windows: windows,
            unavailableReason: windows.isEmpty ? .unsupported : nil,
            unavailableMessage: windows.isEmpty ? "No subscription limits reported by Codex." : nil
        )
    }

    private static func sorted(_ windows: [Window]) -> [Window] {
        var seen = Set<String>()
        return windows.filter { seen.insert($0.id).inserted }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

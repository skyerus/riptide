import Foundation

public struct SessionConfigOption: Identifiable, Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case model
        case modelConfig = "model_config"
        case thoughtLevel = "thought_level"
        case speed
        case serviceTier = "service_tier"
        case executionRuntime = "execution_runtime"
    }

    public struct Choice: Identifiable, Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let description: String?
        public let group: String?

        public init(id: String, name: String, description: String? = nil, group: String? = nil) {
            self.id = id
            self.name = name
            self.description = description
            self.group = group
        }
    }

    public let id: String
    public let name: String
    public let category: Category
    public let currentValue: String
    public let choices: [Choice]
    var isBoolean = false

    public init(id: String, name: String, category: Category, currentValue: String, choices: [Choice],
                isBoolean: Bool = false) {
        self.id = id
        self.name = name
        self.category = category
        self.currentValue = currentValue
        self.choices = choices
        self.isBoolean = isBoolean
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, category, currentValue, choices, isBoolean
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        category = try container.decode(Category.self, forKey: .category)
        currentValue = try container.decode(String.self, forKey: .currentValue)
        choices = try container.decode([Choice].self, forKey: .choices)
        isBoolean = try container.decodeIfPresent(Bool.self, forKey: .isBoolean) ?? false
    }

    public var currentName: String? {
        currentChoice?.name ?? Self.fallbackName(currentValue, category: category)
    }

    public var currentChoice: Choice? { choices.first { $0.id == currentValue } }

    public var fastMode: Bool? {
        guard let standardSpeedID, let fastSpeedID,
              [standardSpeedID, fastSpeedID].contains(currentValue) else { return nil }
        return currentValue == fastSpeedID
    }

    public var standardSpeedID: String? {
        if category == .speed, choices.count == 2 { return choices.first?.id }
        guard category == .serviceTier else { return nil }
        return choices.first { $0.id == "normal" || $0.id == "default" }?.id
    }

    public var fastSpeedID: String? {
        if category == .speed, choices.count == 2 { return choices.last?.id }
        guard category == .serviceTier else { return nil }
        return choices.first { $0.id == "fast" }?.id
    }

    static func parse(_ options: [JSON]) -> [Self] {
        options.compactMap { option in
            guard let id = option["id"]?.string,
                  let name = option["name"]?.string, let kind = option["category"]?.string,
                  let category = Category(rawValue: kind == "other" && ["service_tier", "execution_runtime"].contains(id) ? id : kind) else { return nil }
            if category == .speed, option["type"] == "boolean", case .boolean(let enabled)? = option["currentValue"] {
                return Self(id: id, name: name, category: category, currentValue: enabled ? "true" : "false",
                            choices: [
                                Choice(id: "false", name: "Off", description: nil, group: nil),
                                Choice(id: "true", name: "On", description: nil, group: nil),
                            ], isBoolean: true)
            }
            guard option["type"] == "select",
                  let current = option["currentValue"]?.string,
                  let entries = option["options"]?.array else { return nil }
            var values = Set<String>()
            let choices = entries.flatMap { group in
                (group["options"]?.array ?? [group]).compactMap { entry -> Choice? in
                    guard let value = entry["value"]?.string, let name = entry["name"]?.string,
                          values.insert(value).inserted else { return nil }
                    let labels = displayLabels(name, value: value, category: category)
                    let groupName = group["options"]?.array == nil ? nil : group["name"]?.string
                    return Choice(id: value, name: labels.name, description: entry["description"]?.string,
                                  group: groupName ?? labels.provider)
                }
            }
            return Self(id: id, name: name, category: category, currentValue: current, choices: choices)
        }
    }

    static func reportedModelName(in response: JSON) -> String? {
        guard let models = response["models"], let current = models["currentModelId"]?.string else { return nil }
        let choice = models["availableModels"]?.array?.first { $0["modelId"]?.string == current }
        if let name = choice?["name"]?.string, !name.isEmpty {
            return displayLabels(name, value: current, category: .model).name
        }
        return fallbackName(current, category: .model)
    }

    private static func fallbackName(_ value: String, category: Category) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if category == .model, let rawModel = name.split(separator: ":").last {
            let model = String(rawModel)
            let compactName = compactModelName(model)
            if compactName != model { return compactName }
        }
        return displayLabels(name, value: name, category: category).name
    }

    static func displayLabels(_ name: String, value: String, category: Category) -> (name: String, provider: String?) {
        switch category {
        case .model:
            if let split = name.range(of: " · ") {
                let model = String(name[split.upperBound...])
                if !model.isEmpty, value == model || value.hasSuffix(":\(model)") {
                    return (compactModelName(model), String(name[..<split.lowerBound]))
                }
            }
            return (compactModelName(name), nil)
        case .thoughtLevel:
            switch name.lowercased() {
            case "xhigh", "extra-high", "extra_high": return ("Extra High", nil)
            case "none", "minimal", "low", "medium", "high", "max", "ultra": return (name.capitalized, nil)
            default: return (name, nil)
            }
        case .modelConfig, .speed, .serviceTier, .executionRuntime:
            return (name, nil)
        }
    }

    private static func compactModelName(_ name: String) -> String {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard (3...4).contains(parts.count), parts[0] == "gpt" else { return name }
        let version = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard version.first == "6", version.count <= 2,
              version.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              !parts[2].isEmpty, parts[2].allSatisfy(\.isLetter) else { return name }
        let shortName = "\(parts[1]) \(parts[2].capitalized)"
        if parts.count == 3 { return shortName }
        let size = parts[3].dropLast()
        guard parts[3].last == "k", !size.isEmpty, size.allSatisfy(\.isNumber) else { return name }
        return "\(shortName) · \(parts[3].uppercased())"
    }
}

public struct ContextUsage: Equatable, Sendable {
    public let used: Int
    public let capacity: Int

    public var fraction: Double {
        min(Double(used) / Double(capacity), 1)
    }

    public init?(used: Int, capacity: Int) {
        guard used >= 0, capacity > 0 else { return nil }
        self.used = used
        self.capacity = capacity
    }
}

public struct OpenedSession: Sendable {
    public let id: String
    public let configOptions: [SessionConfigOption]?
    public let events: [ACPEvent]
    public var nativeSessionKey: String? = nil
    var reportedModelName: String? = nil
    var acceptsImages = false
    var supportsDictation = false
    var supportsAntigravityDictation = false
    var supportsAntigravityCall = false
    var supportsSteering = false
    var supportsSteeringAttachments = false
    var supportsUsage = false
    public var localSender: String? = nil
    var historySnapshot: ChatHistorySnapshot? = nil
    var reusedCachedHistoryUnchanged = false
    var reusedCachedHistoryDeltaBase: ChatHistoryCheckpoint? = nil
    var reusedCachedHistoryDeltaBaseUpdateCount: Int? = nil
    var observedTurnWorking: Bool? = nil
}

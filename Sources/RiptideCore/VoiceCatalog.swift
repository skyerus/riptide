import Foundation

public enum VoiceHarness: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case codex
    case antigravity

    public var id: Self { self }

    public var title: String {
        switch self {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    public var pickerTitle: String {
        switch self {
        case .codex: "Choose Codex’s Voice"
        case .antigravity: "Choose Antigravity’s Voice"
        }
    }

    public var subtitle: String {
        switch self {
        case .codex: "Powered by GPT-Live"
        case .antigravity: "Powered by Gemini Live"
        }
    }

    public var runtimeID: String {
        switch self {
        case .codex: "codex_app_server"
        case .antigravity: "antigravity_acp"
        }
    }

    public var defaultVoiceID: String {
        switch self {
        case .codex: "cove"
        case .antigravity: "Fola"
        }
    }

    public static func forRuntime(_ runtimeID: String?) -> Self {
        runtimeID == "antigravity_acp" ? .antigravity : .codex
    }
}

public struct VoiceOption: Identifiable, Equatable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    public let isDefault: Bool

    public init(id: String, name: String, description: String? = nil, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.description = description
        self.isDefault = isDefault
    }
}

public struct VoiceRouteCatalog: Equatable, Sendable {
    public let voices: [String]
    public let supportsPreview: Bool

    public init(voices: [String], supportsPreview: Bool = false) {
        self.voices = voices
        self.supportsPreview = supportsPreview
    }
}

public enum VoiceCatalog {
    public static let codexDefaults: [VoiceOption] = [
        VoiceOption(id: "arbor", name: "Arbor", description: "Easygoing and versatile"),
        VoiceOption(id: "breeze", name: "Breeze", description: "Animated and earnest"),
        VoiceOption(id: "cove", name: "Cove", description: "Composed and direct", isDefault: true),
        VoiceOption(id: "ember", name: "Ember", description: "Confident and optimistic"),
        VoiceOption(id: "juniper", name: "Juniper", description: "Open and upbeat"),
        VoiceOption(id: "maple", name: "Maple", description: "Cheerful and candid"),
        VoiceOption(id: "sol", name: "Sol", description: "Savvy and relaxed"),
        VoiceOption(id: "spruce", name: "Spruce", description: "Calm and affirming"),
        VoiceOption(id: "vale", name: "Vale", description: "Bright and inquisitive"),
    ]

    public static let antigravityDefaults: [VoiceOption] = [
        VoiceOption(id: "Fola", name: "Fola", description: "Clear and friendly", isDefault: true),
        VoiceOption(id: "Arlo", name: "Arlo", description: "Gemini Live voice"),
        VoiceOption(id: "Cleo", name: "Cleo", description: "Gemini Live voice"),
        VoiceOption(id: "Finn", name: "Finn", description: "Gemini Live voice"),
        VoiceOption(id: "Gero", name: "Gero", description: "Gemini Live voice"),
        VoiceOption(id: "Lora", name: "Lora", description: "Gemini Live voice"),
        VoiceOption(id: "Neno", name: "Neno", description: "Gemini Live voice"),
        VoiceOption(id: "Olin", name: "Olin", description: "Gemini Live voice"),
        VoiceOption(id: "Tari", name: "Tari", description: "Gemini Live voice"),
    ]

    public static func defaults(for harness: VoiceHarness) -> [VoiceOption] {
        switch harness {
        case .codex: codexDefaults
        case .antigravity: antigravityDefaults
        }
    }

    public static func option(for wireID: String, harness: VoiceHarness) -> VoiceOption {
        let trimmed = wireID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = defaults(for: harness).first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return VoiceOption(id: trimmed, name: match.name, description: match.description, isDefault: match.isDefault)
        }
        let fallbackDescription = harness == .antigravity ? "Gemini Live voice" : "GPT-Live voice"
        return VoiceOption(id: trimmed, name: trimmed.capitalized, description: fallbackDescription,
                           isDefault: trimmed.caseInsensitiveCompare(harness.defaultVoiceID) == .orderedSame)
    }

    public static func resolve(wireVoices: [String], for harness: VoiceHarness) -> [VoiceOption] {
        var seen = Set<String>()
        let unique = wireVoices.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
        let canonicalOrder = defaults(for: harness).map(\.id)
        let ordered = unique.sorted { lhs, rhs in
            let leftIndex = canonicalOrder.firstIndex { $0.caseInsensitiveCompare(lhs) == .orderedSame }
            let rightIndex = canonicalOrder.firstIndex { $0.caseInsensitiveCompare(rhs) == .orderedSame }
            switch (leftIndex, rightIndex) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
        }
        return ordered.map { option(for: $0, harness: harness) }
    }
}

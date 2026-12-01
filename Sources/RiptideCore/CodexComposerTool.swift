import Foundation

public struct CodexComposerTool: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case skill, plugin
    }

    public let kind: Kind
    public let name: String
    public let title: String
    public let detail: String?
    let path: String

    public var id: String { "\(kind.rawValue):\(path)" }
    public var label: String { kind == .skill ? "$\(name)" : "@\(title)" }

    var input: JSON {
        ["type": .string(kind == .skill ? "skill" : "mention"), "name": .string(name), "path": .string(path)]
    }

    init?(skill: JSON) {
        guard skill["enabled"] == .boolean(true),
              let name = Self.nonEmpty(skill["name"]), let path = Self.nonEmpty(skill["path"]) else { return nil }
        kind = .skill
        self.path = path
        self.name = name
        title = Self.nonEmpty(skill["interface"]?["displayName"]) ?? name
        detail = Self.nonEmpty(skill["interface"]?["shortDescription"])
            ?? Self.nonEmpty(skill["shortDescription"]) ?? Self.nonEmpty(skill["description"])
    }

    init?(plugin: JSON, marketplace: JSON) {
        guard plugin["installed"] == .boolean(true), plugin["enabled"] == .boolean(true),
              plugin["availability"] == nil || plugin["availability"] == "AVAILABLE" || plugin["availability"] == "ENABLED",
              let id = Self.nonEmpty(plugin["id"]), let pluginName = Self.nonEmpty(plugin["name"]) else { return nil }
        kind = .plugin
        path = "plugin://\(id)"
        name = Self.nonEmpty(plugin["interface"]?["displayName"]) ?? pluginName
        title = name
        detail = Self.nonEmpty(plugin["interface"]?["shortDescription"]) ?? Self.nonEmpty(marketplace["name"])
    }

    private static func nonEmpty(_ value: JSON?) -> String? {
        guard let value = value?.string, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
}

public struct CodexComposerToolCatalog: Sendable {
    public let skills: [CodexComposerTool]?
    public let plugins: [CodexComposerTool]?

    init(skills: JSON?, plugins: JSON?, cwd: String) {
        self.skills = skills?["data"]?.array?.first { $0["cwd"] == .string(cwd) }?["skills"]?.array.map {
            Self.uniqueSorted($0.compactMap(CodexComposerTool.init(skill:)))
        }
        self.plugins = plugins?["marketplaces"]?.array.map { marketplaces in
            Self.uniqueSorted(marketplaces.flatMap { marketplace in
                (marketplace["plugins"]?.array ?? []).compactMap { .init(plugin: $0, marketplace: marketplace) }
            })
        }
    }

    private static func uniqueSorted(_ tools: [CodexComposerTool]) -> [CodexComposerTool] {
        var ids = Set<String>()
        return tools.filter { ids.insert($0.id).inserted }.sorted { left, right in
            let order = left.title.localizedStandardCompare(right.title)
            return order == .orderedSame ? left.id < right.id : order == .orderedAscending
        }
    }
}

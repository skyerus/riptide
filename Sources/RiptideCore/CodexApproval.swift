import Foundation

public enum CodexApprovalDecision: String, CaseIterable, Sendable {
    case accept, acceptForSession, decline, cancel

    public var grantsAccess: Bool { self == .accept || self == .acceptForSession }
}

public struct CodexChatApproval: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable { case command, network, files, mcpTool, permissions, input, host }

    public struct NetworkScope: Equatable, Sendable {
        public let host: String
        public let transport: String

        init?(_ value: JSON) {
            guard let host = value["host"]?.string,
                  (1...512).contains(host.utf8.count),
                  host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-.[]:_".contains($0)) })
            else { return nil }
            switch value["protocol"]?.string {
            case "http": transport = "HTTP"
            case "https": transport = "HTTPS"
            case "socks5Tcp": transport = "SOCKS5 TCP"
            case "socks5Udp": transport = "SOCKS5 UDP"
            default: return nil
            }
            self.host = host
        }
    }

    public struct FileChange: Equatable, Sendable {
        public enum Operation: String, Sendable { case add, delete, update }

        public let path: String
        public let operation: Operation
        public let destination: String?
        public let diff: String

        init?(_ value: JSON) {
            guard let path = approvalText(value["path"], limit: 4_096, singleLine: true),
                  let rawType = value["kind"]?["type"]?.string,
                  let operation = Operation(rawValue: rawType),
                  let diff = value["diff"]?.string, diff.utf8.count <= 32_768,
                  diff.unicodeScalars.allSatisfy({ safeApprovalScalar($0, lineBreaks: true) }) else { return nil }
            let rawDestination = value["kind"]?["move_path"]
            let destination = approvalText(rawDestination, limit: 4_096, singleLine: true)
            if let rawDestination, rawDestination != .null, operation != .update || destination == nil { return nil }
            self.path = path
            self.operation = operation
            self.destination = destination
            self.diff = diff
        }

        static func changes(_ value: JSON?) -> [Self]? {
            guard let rows = value?.array, (1...32).contains(rows.count) else { return nil }
            let changes = rows.compactMap(Self.init)
            guard changes.count == rows.count,
                  changes.reduce(0, { $0 + $1.diff.utf8.count }) <= 65_536 else { return nil }
            return changes
        }
    }

    public struct MCPToolScope: Equatable, Sendable {
        public let server: String
        public let tool: String
        public let connector: String?
        public let environment: String?
        public let arguments: String?
        let offersSession: Bool

        init?(_ params: JSON) {
            let meta = params["_meta"]
            let schema = params["requestedSchema"]
            guard params["mode"] == "form",
                  meta?["codex_approval_kind"] == "mcp_tool_call",
                  meta?["codex_requires_user_input"] == nil || meta?["codex_requires_user_input"] == .boolean(false),
                  case .object(let fields) = schema, fields["type"] == "object", fields["properties"] == [:],
                  Set(fields.keys).isSubset(of: ["type", "properties", "required"]),
                  fields["required"] == nil || fields["required"] == .array([]),
                  let server = approvalText(params["serverName"], limit: 512, singleLine: true),
                  let tool = approvalText(meta?["tool_name"], limit: 512, singleLine: true),
                  approvalText(params["message"], limit: 4_096) != nil else { return nil }
            let rawTurn = params["turnId"]
            if let rawTurn, rawTurn != .null, approvalText(rawTurn, limit: 512, singleLine: true) == nil { return nil }
            let rawEnvironment = params["environmentId"]
            let environment = approvalText(rawEnvironment, limit: 512, singleLine: true)
            if let rawEnvironment, rawEnvironment != .null, environment == nil { return nil }
            let rawConnector = meta?["connector_name"] ?? meta?["connector_id"]
            let connector = approvalText(rawConnector, limit: 512, singleLine: true)
            if let rawConnector, rawConnector != .null, connector == nil { return nil }
            let arguments: String?
            if let rawArguments = meta?["tool_params"], rawArguments != .null {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
                guard let data = try? encoder.encode(rawArguments), data.count <= 16_384,
                      let text = String(data: data, encoding: .utf8),
                      text.unicodeScalars.allSatisfy({ safeApprovalScalar($0, lineBreaks: true) }) else { return nil }
                arguments = text
            } else {
                arguments = nil
            }
            let persistence = meta?["persist"]
            if let persistence, persistence != .null {
                let modes = persistence.array ?? [persistence]
                guard !modes.isEmpty, modes.allSatisfy({ $0 == "session" || $0 == "always" }) else { return nil }
                offersSession = modes.contains("session")
            } else {
                offersSession = false
            }
            self.server = server
            self.tool = tool
            self.connector = connector
            self.environment = environment
            self.arguments = arguments
        }
    }

    public struct PermissionScope: Equatable, Sendable {
        public struct Path: Hashable, Sendable {
            public enum Access: String, Sendable { case read, write }
            public let path: String
            public let access: Access
        }

        public let paths: [Path]
        public let network: Bool
        public let environment: String?
        private let permissions: JSON

        init?(_ params: JSON) {
            guard case .object(let profile) = params["permissions"],
                  Set(profile.keys).isSubset(of: ["fileSystem", "network"]) else { return nil }
            var paths: [Path] = []
            var grant: [String: JSON] = [:]
            if let filesystem = profile["fileSystem"], filesystem != .null {
                guard let filePaths = Self.filePaths(filesystem) else { return nil }
                paths = filePaths
                grant["fileSystem"] = filesystem
            }
            var network = false
            if let scope = profile["network"], scope != .null {
                guard scope == ["enabled": .boolean(true)] else { return nil }
                network = true
                grant["network"] = scope
            }
            guard network || !paths.isEmpty else { return nil }
            let rawEnvironment = params["environmentId"]
            let environment = approvalText(rawEnvironment, limit: 512, singleLine: true)
            if let rawEnvironment, rawEnvironment != .null, environment == nil { return nil }
            self.environment = environment
            self.paths = paths
            self.network = network
            permissions = .object(grant)
        }

        func reply(_ decision: CodexApprovalDecision) -> JSON {
            ["permissions": decision.grantsAccess ? permissions : [:],
             "scope": decision == .acceptForSession ? "session" : "turn"]
        }

        private static func filePaths(_ value: JSON) -> [Path]? {
            guard case .object(let fields) = value, Set(fields.keys).isSubset(of: ["read", "write", "entries", "globScanMaxDepth"]),
                  fields["globScanMaxDepth"] == nil || fields["globScanMaxDepth"] == .null,
                  let read = legacyPaths(fields["read"], access: .read),
                  let write = legacyPaths(fields["write"], access: .write) else { return nil }
            let legacy = read + write
            guard let entries = fields["entries"], entries != .null else {
                return (1...32).contains(legacy.count) && Set(legacy).count == legacy.count ? legacy : nil
            }
            guard let rows = entries.array, (1...32).contains(rows.count) else { return nil }
            var paths: [Path] = []
            for row in rows {
                guard case .object(let item) = row, Set(item.keys) == ["path", "access"],
                      let rawAccess = item["access"]?.string, let access = Path.Access(rawValue: rawAccess),
                      case .object(let target) = item["path"], Set(target.keys) == ["type", "path"], target["type"] == "path",
                      let path = concretePath(target["path"]) else { return nil }
                paths.append(Path(path: path, access: access))
            }
            guard Set(paths).count == paths.count,
                  read.isEmpty || Set(read) == Set(paths.filter { $0.access == .read }),
                  write.isEmpty || Set(write) == Set(paths.filter { $0.access == .write }) else { return nil }
            return paths
        }

        private static func legacyPaths(_ value: JSON?, access: Path.Access) -> [Path]? {
            guard let value, value != .null else { return [] }
            guard let rows = value.array, rows.count <= 32 else { return nil }
            let paths = rows.compactMap { concretePath($0).map { Path(path: $0, access: access) } }
            return paths.count == rows.count ? paths : nil
        }

        private static func concretePath(_ value: JSON?) -> String? {
            guard let path = approvalText(value, limit: 4_096, singleLine: true),
                  path.hasPrefix("/"), path != "/", !path.hasPrefix("//"),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            return path
        }
    }

    public let id = UUID()
    public let kind: Kind
    public let command: String?
    public let cwd: String?
    public let reason: String?
    public let network: NetworkScope?
    public let grantRoot: String?
    public let questions: [CodexInputQuestion]?
    public let mcpTool: MCPToolScope?
    public let permissionScope: PermissionScope?
    public internal(set) var fileChanges: [FileChange]?

    let turnID: String?
    let fileItem: CodexFileApprovalItem?
    private let offeredDecisions: [CodexApprovalDecision]

    public var isInput: Bool { kind == .input }
    public var canAllow: Bool { decisions.contains(.accept) }
    public var canDecline: Bool { decisions.contains(.decline) }
    public var decisions: [CodexApprovalDecision] {
        if kind == .files && fileChanges == nil { return offeredDecisions.filter { !$0.grantsAccess } }
        return offeredDecisions
    }

    init(method: String, params: JSON) {
        let turnID = params["turnId"]?.string
        let itemID = params["itemId"]?.string
        let item: CodexFileApprovalItem? = if let turnID, !turnID.isEmpty, let itemID, !itemID.isEmpty {
            CodexFileApprovalItem(turn: turnID, item: itemID)
        } else {
            nil
        }
        let command = approvalText(params["command"], limit: 16_384)
        let cwd = approvalText(params["cwd"], limit: 4_096, singleLine: true)
        let context = params["networkApprovalContext"]
        let rawDecisions = params["availableDecisions"]
        let hasDecisionList = rawDecisions != nil && rawDecisions != .null
        let decisionList = rawDecisions?.array?.compactMap { $0.string.flatMap(CodexApprovalDecision.init(rawValue:)) } ?? []
        let rawRoot = params["grantRoot"]
        let hasRoot = rawRoot != nil && rawRoot != .null
        let hasNetwork = context != nil && context != .null
        let rawPermissions = params["additionalPermissions"]
        let hasAdditionalPermissions = rawPermissions != nil && rawPermissions != .null
        self.turnID = turnID
        self.command = command
        self.cwd = cwd
        let mcpTool = method == "mcpServer/elicitation/request" ? MCPToolScope(params) : nil
        let permissions = method == "item/permissions/requestApproval" && item != nil && cwd != nil
            ? PermissionScope(params) : nil
        self.mcpTool = mcpTool
        permissionScope = permissions
        reason = if mcpTool != nil {
            approvalText(params["message"], limit: 4_096)
        } else if permissions != nil {
            approvalText(params["reason"], limit: 4_096)
        } else {
            params["reason"]?.string.map { String($0.prefix(1_200)) }
        }
        network = context.flatMap(NetworkScope.init)
        grantRoot = approvalText(rawRoot, limit: 4_096, singleLine: true)

        switch method {
        case "item/commandExecution/requestApproval":
            let rawKind = params["kind"]
            let isCommand = rawKind == nil || rawKind == "command"
            kind = isCommand ? (hasNetwork ? .network : .command) : .host
            fileItem = nil
            questions = nil
            let choices = hasDecisionList ? decisionList : [.accept, .decline]
            let canShowCommand = command != nil && (params["cwd"] == nil || params["cwd"] == .null || cwd != nil)
            let canShowNetwork = network != nil && item != nil && hasDecisionList
            let scopeIsValid = (params["turnId"] == nil || turnID?.isEmpty == false) &&
                (params["itemId"] == nil || itemID?.isEmpty == false)
            let canGrant = isCommand && !hasAdditionalPermissions && scopeIsValid &&
                (hasNetwork ? canShowNetwork : canShowCommand)
            let canGrantForSession = canGrant && item != nil && (hasNetwork || cwd != nil)
            offeredDecisions = CodexApprovalDecision.allCases.filter { decision in
                guard choices.contains(decision) else { return false }
                switch decision {
                case .accept: return canGrant
                case .acceptForSession: return canGrantForSession
                case .decline, .cancel: return true
                }
            }
        case "item/fileChange/requestApproval":
            kind = .files
            fileItem = item
            questions = nil
            // The v2 response defines all four decisions. The first-party patch
            // approval UI offers a session grant when the affected files are known.
            let choices = hasDecisionList ? decisionList : CodexApprovalDecision.allCases
            offeredDecisions = CodexApprovalDecision.allCases.filter { decision in
                choices.contains(decision) && (!decision.grantsAccess || (item != nil && !hasRoot))
            }
        case "mcpServer/elicitation/request":
            kind = mcpTool == nil ? .host : .mcpTool
            fileItem = nil
            questions = nil
            if let mcpTool {
                offeredDecisions = mcpTool.offersSession && turnID?.isEmpty == false
                    ? [.accept, .acceptForSession, .cancel] : [.accept, .cancel]
            } else {
                offeredDecisions = []
            }
        case "item/permissions/requestApproval":
            kind = permissions == nil ? .host : .permissions
            fileItem = nil
            questions = nil
            offeredDecisions = permissions == nil ? [] : [.accept, .acceptForSession, .decline]
        case "item/tool/requestUserInput":
            kind = .input
            fileItem = nil
            offeredDecisions = []
            let raw = params["questions"]?.array ?? []
            let parsed = (1...3).contains(raw.count) ? raw.compactMap(CodexInputQuestion.init) : []
            questions = !parsed.isEmpty && parsed.count == raw.count &&
                Set(parsed.map(\.id)).count == parsed.count ? parsed : nil
        default:
            kind = .host
            fileItem = nil
            questions = nil
            offeredDecisions = []
        }
    }

    func reply(_ decision: CodexApprovalDecision) -> JSON {
        if let permissionScope { return permissionScope.reply(decision) }
        if kind == .mcpTool {
            switch decision {
            case .accept:
                return ["action": "accept", "content": .null]
            case .acceptForSession:
                return ["action": "accept", "content": .null, "_meta": ["persist": "session"]]
            case .cancel:
                return ["action": "cancel", "content": .null, "_meta": ["codex_approval_cancellation_reason": "user"]]
            case .decline:
                return ["action": "decline", "content": .null]
            }
        }
        return ["decision": .string(decision.rawValue)]
    }
}

struct CodexFileApprovalItem: Hashable, Sendable {
    let turn: String
    let item: String
}

private func approvalText(_ value: JSON?, limit: Int, singleLine: Bool = false) -> String? {
    guard let text = value?.string, text.utf8.count <= limit,
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          text.unicodeScalars.allSatisfy({ safeApprovalScalar($0, lineBreaks: !singleLine) }) else { return nil }
    return text
}

private func safeApprovalScalar(_ scalar: Unicode.Scalar, lineBreaks: Bool) -> Bool {
    switch scalar.value {
    case 9, 10, 13: lineBreaks
    case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069: false
    default: true
    }
}

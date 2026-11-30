import Foundation

public enum CodexApprovalDecision: String, CaseIterable, Sendable {
    case accept, acceptForSession, decline, cancel

    var grantsAccess: Bool { self == .accept || self == .acceptForSession }
}

public struct CodexChatApproval: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable { case command, network, files, input, host }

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

    public let id = UUID()
    public let kind: Kind
    public let command: String?
    public let cwd: String?
    public let reason: String?
    public let network: NetworkScope?
    public let grantRoot: String?
    public let questions: [CodexInputQuestion]?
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
        reason = params["reason"]?.string.map { String($0.prefix(1_200)) }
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

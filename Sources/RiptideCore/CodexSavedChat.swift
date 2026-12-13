import Foundation

public struct CodexChatSummary: Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let status: CodexChatStatus
    public let updatedAt: Date?
    public let workingDirectory: String?
    public let attachedToThreadID: String?
    public let canHaveAttachedChats: Bool
    public let hasPaginatedHistory: Bool

    public init(id: String, title: String) {
        self.init(id: id, title: title, status: .unknown, updatedAt: nil, workingDirectory: nil,
                  attachedToThreadID: nil, canHaveAttachedChats: false, hasPaginatedHistory: false)
    }

    private init(id: String, title: String, status: CodexChatStatus, updatedAt: Date?,
                 workingDirectory: String?, attachedToThreadID: String?, canHaveAttachedChats: Bool,
                 hasPaginatedHistory: Bool) {
        self.id = id
        self.title = title
        self.status = status
        self.updatedAt = updatedAt
        self.workingDirectory = workingDirectory
        self.attachedToThreadID = attachedToThreadID
        self.canHaveAttachedChats = canHaveAttachedChats
        self.hasPaginatedHistory = hasPaginatedHistory
    }

    func renamed(to title: String) -> Self {
        .init(id: id, title: String(title.prefix(100)), status: status, updatedAt: updatedAt,
              workingDirectory: workingDirectory, attachedToThreadID: attachedToThreadID,
              canHaveAttachedChats: canHaveAttachedChats, hasPaginatedHistory: hasPaginatedHistory)
    }

    init?(_ thread: JSON) {
        guard let id = thread["id"]?.string, !id.isEmpty else { return nil }
        self.id = id
        title = [thread["name"]?.string, thread["preview"]?.string].compactMap { $0 }
            .first { !$0.isEmpty }.map { String($0.prefix(100)) } ?? "Untitled chat"
        status = CodexChatStatus(thread["status"])
        updatedAt = thread["updatedAt"]?.integer.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        workingDirectory = thread["cwd"]?.string
        attachedToThreadID = thread["attachedToThreadId"]?.string
        hasPaginatedHistory = thread["historyMode"] == "paginated"
        canHaveAttachedChats = thread["attachedToThreadId"] != nil && hasPaginatedHistory
    }
}

public struct CodexChatSearchResult: Identifiable, Sendable {
    public let chat: CodexChatSummary
    public let snippet: String?
    public var id: String { chat.id }
}

public enum CodexChatStatus: Hashable, Sendable {
    case unknown, idle, active, approval, input

    public var hasActiveTurn: Bool { self == .active || self == .approval || self == .input }

    init(_ status: JSON?) {
        switch status?["type"]?.string {
        case "idle": self = .idle
        case "active":
            let flags = status?["activeFlags"]?.array ?? []
            if flags.contains("waitingOnApproval") { self = .approval }
            else if flags.contains("waitingOnUserInput") { self = .input }
            else { self = .active }
        default: self = .unknown
        }
    }
}

public struct CodexChatMessage: Equatable, Identifiable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case commentary
        case partialAnswer = "partial_answer"
        case finalAnswer = "final_answer"
    }

    public let id: String
    public let role: ChatRole
    public var text: String
    public private(set) var photos: [TranscriptPhoto] = []
    public private(set) var isPlainTextPrompt = false
    public var streaming: Bool
    public var phase: Phase?
    public fileprivate(set) var receipt: MessageReceipt?

    init?(_ item: JSON, starting: Bool = false) {
        guard let id = item["id"]?.string else { return nil }
        switch item["type"]?.string {
        case "userMessage":
            role = .user
            var paragraphs: [String] = []
            let content = item["content"]?.array ?? []
            if content.count == 1, let block = content.first, block["type"] == "text",
               let prompt = block["text"]?.string, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isPlainTextPrompt = (block["text_elements"] == nil || block["text_elements"] == .array([]))
                    && (block["textElements"] == nil || block["textElements"] == .array([]))
            }
            for block in content {
                switch block["type"]?.string {
                case "localImage":
                    guard let path = block["path"]?.string, path.hasPrefix("/") else {
                        photos.append(.init(name: "Photo", source: .unavailable))
                        continue
                    }
                    let file = URL(fileURLWithPath: path)
                    let filename = file.lastPathComponent
                    let directory = file.deletingLastPathComponent()
                    let parts = filename.split(separator: "-", maxSplits: 1)
                    let stagedByRiptide = directory.deletingLastPathComponent().lastPathComponent == "attachments"
                        && UUID(uuidString: directory.lastPathComponent) != nil
                        && parts.count == 2 && parts[0].allSatisfy(\.isNumber)
                    photos.append(.init(name: stagedByRiptide ? String(parts[1]) : filename,
                                        source: stagedByRiptide ? .codexPath(path) : .unavailable))
                case "image":
                    let url = block["url"]?.string ?? ""
                    let pieces = url.split(separator: ",", maxSplits: 1)
                    let bytes = pieces.count == 2 && pieces[0].hasPrefix("data:image/")
                        && pieces[0].hasSuffix(";base64") && pieces[1].utf8.count <= ChatAttachment.codexByteLimit * 2
                        ? Data(base64Encoded: String(pieces[1])) : nil
                    photos.append(.init(name: "Photo", source: bytes.map(TranscriptPhoto.Source.data) ?? .unavailable))
                case "skill":
                    if let name = block["name"]?.string, !name.isEmpty { paragraphs.append("$" + name) }
                case "mention" where block["path"]?.string?.hasPrefix("plugin://") == true:
                    if let name = block["name"]?.string, !name.isEmpty { paragraphs.append("@" + name) }
                default:
                    if let text = block["text"]?.string { paragraphs.append(text) }
                }
            }
            text = paragraphs.joined(separator: "\n")
        case "agentMessage":
            role = .assistant
            text = item["text"]?.string ?? ""
        case "imageGeneration", "extension":
            guard !starting, item["status"] == "completed",
                  item["type"] == "imageGeneration" || item["kind"] == "image_gen.generation" else { return nil }
            role = .assistant
            text = ""
            let photoSource: TranscriptPhoto.Source
            if let bytes = TranscriptPhoto.imageData(item["result"]?.string) {
                photoSource = .data(bytes)
            } else if let path = item["savedPath"]?.string, path.hasPrefix("/") {
                photoSource = .codexGeneratedPath(path)
            } else {
                photoSource = .unavailable
            }
            photos = [TranscriptPhoto(name: "Generated image", source: photoSource)]
        default:
            return nil
        }
        guard !text.isEmpty || !photos.isEmpty || (starting && role == .assistant) else { return nil }
        self.id = id
        streaming = starting
        phase = item["phase"]?.string.flatMap(Phase.init(rawValue:))
        receipt = role == .user ? .delivered : nil
    }

    public init(id: String, role: ChatRole, text: String, streaming: Bool, phase: Phase? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.streaming = streaming
        self.phase = phase
        receipt = role == .user ? .delivered : nil
    }
}

public enum CodexTranscriptEntry: Identifiable, Sendable {
    public enum ID: Hashable, Sendable {
        case message(String)
        case contextCompaction(String)
        case artifact(CodexTurnArtifact.Kind, String)
    }

    case message(CodexChatMessage)
    case contextCompaction(ContextCompaction)
    case artifact(CodexTurnArtifact)

    public var id: ID {
        switch self {
        case .message(let message): .message(message.id)
        case .contextCompaction(let compaction): .contextCompaction(compaction.id)
        case .artifact(let artifact): .artifact(artifact.kind, artifact.id)
        }
    }

    var message: CodexChatMessage? {
        guard case .message(let message) = self else { return nil }
        return message
    }
}

public struct CodexTranscriptTurn: Identifiable, Sendable {
    public let id: String
    public private(set) var entries: [CodexTranscriptEntry] = []
    public private(set) var progress = CodexTurnProgress()
    public private(set) var turnDiff: String?
    public private(set) var fileChanges: [CodexFileChange] = []

    public init(id: String) { self.id = id }

    init?(history: JSON, readOnly: Bool = false) {
        guard let id = history["id"]?.string, !id.isEmpty else { return nil }
        self.id = id
        let inProgress = !readOnly && history["status"] == "inProgress"
        for item in history["items"]?.array ?? [] {
            if var message = CodexChatMessage(item) {
                message.streaming = inProgress && message.role == .assistant
                upsert(message)
            } else if let compaction = ContextCompaction(historicalItem: item, turnInProgress: inProgress) {
                upsert(compaction)
            } else if let artifact = CodexTurnArtifact(item, starting: inProgress && item["completedAtMs"]?.integer == nil) {
                upsert(artifact)
            } else if let work = CodexWorkItem(item, completed: !inProgress) {
                apply(.item(work))
            }
            if let change = CodexFileChange(item) { upsert(change) }
        }
    }

    public var messages: [CodexChatMessage] { entries.compactMap(\.message) }
    public var replyText: String? {
        Self.replyText(in: messages) ?? entries.reversed().lazy.compactMap { entry in
            guard case .artifact(let artifact) = entry, artifact.kind != .reviewTarget,
                  !artifact.text.isEmpty else { return nil }
            return artifact.text
        }.first
    }

    public var isReviewing: Bool {
        entries.contains { entry in
            guard case .artifact(let artifact) = entry else { return false }
            return artifact.kind == .reviewTarget
        }
    }

    public var isCompactingContext: Bool {
        entries.contains {
            guard case .contextCompaction(let compaction) = $0 else { return false }
            return compaction.isRunning
        }
    }

    public func visibleMessages(isActive: Bool) -> [CodexChatMessage] {
        visibleEntries(isActive: isActive).compactMap(\.message)
    }

    public func visibleEntries(isActive: Bool) -> [CodexTranscriptEntry] {
        guard !isActive else { return entries }
        return entries.filter {
            switch $0 {
            case .message(let message): message.phase != .commentary
            case .contextCompaction(let compaction): !compaction.isRunning
            case .artifact(let artifact): !artifact.text.isEmpty
            }
        }
    }

    static func replyText(in messages: [CodexChatMessage]) -> String? {
        let replies = messages.lazy.filter { $0.role == .assistant && $0.phase != .commentary && !$0.text.isEmpty }
        return (replies.first { $0.phase == .finalAnswer } ?? replies.first)?.text
    }

    public mutating func upsert(_ message: CodexChatMessage) {
        let index = entries.firstIndex { $0.id == .message(message.id) } ?? entries.endIndex
        var message = message
        if index == entries.endIndex {
            entries.append(.message(message))
        } else {
            if entries[index].message?.receipt == .seen { message.receipt = .seen }
            entries[index] = .message(message)
        }
        if message.role == .assistant, !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            markPromptsSeen(before: index)
        }
    }

    private mutating func markPromptsSeen(before endIndex: Int) {
        for index in entries.indices.prefix(endIndex) {
            guard var prompt = entries[index].message, prompt.receipt == .delivered else { continue }
            prompt.receipt = .seen
            entries[index] = .message(prompt)
        }
    }

    public mutating func upsert(_ compaction: ContextCompaction) {
        if let index = entries.firstIndex(where: { $0.id == .contextCompaction(compaction.id) }),
           case .contextCompaction(let previous) = entries[index] {
            entries[index] = .contextCompaction(previous.merging(compaction))
        } else {
            entries.append(.contextCompaction(compaction))
        }
    }

    public mutating func appendReply(_ text: String, id: String) {
        if let index = entries.lastIndex(where: { $0.id == .message(id) }),
           case .message(var message) = entries[index] {
            guard message.streaming else { return }
            entries[index] = .message(CodexChatMessage(id: id, role: message.role, text: "", streaming: true))
            message.text.append(text)
            entries[index] = .message(message)
            if message.role == .assistant, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                markPromptsSeen(before: index)
            }
            return
        }
        upsert(CodexChatMessage(id: id, role: .assistant, text: text, streaming: true))
    }

    public mutating func upsert(_ artifact: CodexTurnArtifact) {
        let entry = CodexTranscriptEntry.artifact(artifact)
        let index = entries.firstIndex(where: { $0.id == entry.id }) ?? entries.endIndex
        if index == entries.endIndex {
            entries.append(entry)
        } else if case .artifact(let previous) = entries[index] {
            if artifact.streaming && (!previous.streaming || artifact.text.isEmpty) { return }
            entries[index] = entry
        }
        if artifact.kind != .reviewTarget, !artifact.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            markPromptsSeen(before: index)
        }
    }

    public mutating func appendPlan(_ text: String, id: String) {
        if let index = entries.lastIndex(where: { $0.id == .artifact(.plan, id) }),
           case .artifact(var plan) = entries[index] {
            guard plan.streaming else { return }
            entries[index] = .artifact(CodexTurnArtifact(id: id, kind: .plan, text: "", streaming: true))
            plan.text.append(text)
            entries[index] = .artifact(plan)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                markPromptsSeen(before: index)
            }
        } else {
            upsert(CodexTurnArtifact(id: id, kind: .plan, text: text, streaming: true))
        }
    }

    public mutating func finishStreaming() {
        for index in entries.indices {
            switch entries[index] {
            case .message(var message) where message.streaming:
                message.streaming = false
                entries[index] = .message(message)
            case .artifact(var artifact) where artifact.streaming:
                artifact.streaming = false
                entries[index] = .artifact(artifact)
            default:
                break
            }
        }
    }

    public mutating func apply(_ update: CodexWorkUpdate) { progress.apply(update) }

    public mutating func updateDiff(_ source: String) { turnDiff = source }

    public mutating func upsert(_ change: CodexFileChange) {
        if let index = fileChanges.firstIndex(where: { $0.id == change.id }) {
            fileChanges[index] = change
        } else {
            fileChanges.append(change)
        }
    }
}

public struct CodexChatSnapshot: Sendable {
    public let chat: CodexChatSummary
    public let turns: [CodexTranscriptTurn]
    public let activeTurnID: String?
    public let activeTurnStartedAt: Date?
    public let olderTurnsCursor: String?
    public let isReadOnly: Bool
    public let hasDeferredHistoryDetails: Bool
    public let compactActiveTurnID: String?

    init(chat: CodexChatSummary, turns: [CodexTranscriptTurn], activeTurnID: String?, activeTurnStartedAt: Date?,
         olderTurnsCursor: String?, isReadOnly: Bool = false, hasDeferredHistoryDetails: Bool = false,
         compactActiveTurnID: String? = nil) {
        self.chat = chat
        self.turns = turns
        self.activeTurnID = activeTurnID
        self.activeTurnStartedAt = activeTurnStartedAt
        self.olderTurnsCursor = olderTurnsCursor
        self.isReadOnly = isReadOnly
        self.hasDeferredHistoryDetails = hasDeferredHistoryDetails
        self.compactActiveTurnID = compactActiveTurnID
    }

    public var hasOlderTurns: Bool { olderTurnsCursor != nil }
    public var messages: [CodexChatMessage] { turns.flatMap(\.messages) }
    public var working: Bool { activeTurnID != nil }
    public var progress: CodexTurnProgress { turns.first { $0.id == activeTurnID }?.progress ?? .init() }
}

public struct CodexInputQuestion: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public let label: String
        public let detail: String
        public var id: String { label }
    }

    public let id: String
    public let header: String
    public let prompt: String
    public let options: [Option]
    public let acceptsFreeText: Bool

    init?(_ value: JSON) {
        guard value["isSecret"] != .boolean(true), let id = value["id"]?.string, (1...240).contains(id.utf8.count),
              let header = value["header"]?.string, let prompt = value["question"]?.string,
              (1...2_400).contains(prompt.utf8.count) else { return nil }
        self.id = id
        self.header = String(header.prefix(120))
        self.prompt = prompt
        let rows = value["options"]?.array ?? []
        guard rows.count <= 12 else { return nil }
        options = rows.compactMap { option in
            guard let label = option["label"]?.string, (1...320).contains(label.utf8.count) else { return nil }
            return Option(label: label, detail: String((option["description"]?.string ?? "").prefix(600)))
        }
        guard rows.count == options.count, Set(options.map(\.label)).count == options.count else { return nil }
        acceptsFreeText = options.isEmpty || value["isOther"] == .boolean(true)
    }

    func accepts(_ text: String) -> Bool {
        if options.contains(where: { $0.label == text }) { return true }
        return acceptsFreeText && (1...4_000).contains(text.utf8.count) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public enum CodexChatEvent: Sendable {
    case message(CodexChatMessage, turnID: String?)
    case fileChange(CodexFileChange, turnID: String)
    case turnStarted(String, startedAt: Date?)
    case live(CodexLiveEvent)
    case approval(CodexChatApproval)
    case approvalResolved(UUID)
    case progress(CodexWorkUpdate)
    case configOptions([SessionConfigOption])
    case context(ContextUsage?)
    case collaborationMode(CodexCollaborationMode, planAvailable: Bool)
    case goal(CodexChatGoal?)
    case artifact(CodexTurnArtifact, turnID: String)
    case planDelta(turnID: String, itemID: String, text: String)
    case workflowTurn(String)
    case issue(String)
}

import Foundation
import Observation

public enum MessageReceipt: String, Equatable, Sendable {
    case delivered = "Delivered"
    case seen = "Seen"
}

public struct QueuedChatMessage: Identifiable, Sendable {
    public let id = UUID()
    public let text: String
    public let attachments: [ChatAttachment]
    fileprivate var confirmedUndelivered = false
    fileprivate var waitingForConnection = false

    public init(text: String, attachments: [ChatAttachment] = []) {
        self.text = text
        self.attachments = attachments
    }

    public var displayText: String {
        let baseText = PurchaseApprovalSubmission.parse(text)?.displaySummary
            ?? ActionCardSubmission.parse(text)?.displaySummary
            ?? AssistantCitation.plainTextPreview(for: text)
        return ChatAttachment.messageText(baseText, attachments: attachments)
    }
}

public struct ChatEntry: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case message(ChatRole, String)
        case tool(ToolActivity)
        case contextCompaction(ContextCompaction)
        case pairingReceipt(name: String, connected: Bool)
        case jobChange(JobCard)
    }

    public fileprivate(set) var id = UUID()
    var messageID: String?
    public var stableMessageID: String { messageID ?? id.uuidString }
    public fileprivate(set) var content: Content
    public fileprivate(set) var sender: String?
    public fileprivate(set) var photos: [TranscriptPhoto] = []
    public fileprivate(set) var receipt: MessageReceipt?
    public fileprivate(set) var timestamp: Date?
    public fileprivate(set) var isAssistantProgress = false

    public var isConversationMessage: Bool {
        guard !isAssistantProgress, case .message = content else { return false }
        return true
    }

    public var cronInvocation: CronInvocation? {
        guard case .message(.user, let text) = content, sender == nil else { return nil }
        return CronInvocation.parse(text)
    }

    fileprivate struct MessageKey: Hashable {
        let role: ChatRole
        let sender: String?
        let text: String
    }

    fileprivate var assistantSummary: String? {
        guard case .message(.assistant, let text) = content else { return nil }
        if text.isEmpty, photos.contains(where: { if case .agentImage = $0.source { true } else { false } }) {
            return "Image generated on the agent host."
        }
        return text
    }

    fileprivate var messageKey: MessageKey? {
        guard !isAssistantProgress, case .message(let role, let text) = content else { return nil }
        return MessageKey(role: role, sender: sender, text: text)
    }
}

public struct Transcript: Equatable, Sendable {
    public private(set) var entries: [ChatEntry] = []
    public private(set) var activeCompaction: ContextCompaction?
    private var messageIndices: [String: Int] = [:]
    private var toolIndices: [String: Int] = [:]
    private var completedCompactionIDs: Set<String> = []
    private var openMessage: Int?
    private var latestPromptIndex: Int?
    private var activePromptIndex: Int?
    private var visibleProgress: Set<UUID> = []
    private var cachedLatestActivityTimestamp: Date?

    private mutating func noteTimestamp(_ date: Date?) {
        guard let date else { return }
        if let existing = cachedLatestActivityTimestamp {
            if date > existing { cachedLatestActivityTimestamp = date }
        } else {
            cachedLatestActivityTimestamp = date
        }
    }

    public init() {}

    public var latestUserMessageID: UUID? {
        guard let latestPromptIndex else { return nil }
        return entries[latestPromptIndex].id
    }

    public func latestLocalUserMessageID(localSender: String?) -> UUID? {
        entries.last(where: { entry in
            guard case .message(.user, _) = entry.content, !entry.isAssistantProgress else { return false }
            guard entry.cronInvocation == nil else { return false }
            return SenderAttribution.isLocalSender(entry.sender, localSender: localSender)
        })?.id
    }

    /// Returns the active purchase approval turn currently being worked through by the agent, if any.
    public func activePurchaseApproval(working: Bool) -> (entryID: UUID, submission: PurchaseApprovalSubmission)? {
        guard working else { return nil }
        for entry in entries.reversed() where entry.isConversationMessage {
            switch entry.content {
            case .message(.assistant, let text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
            case .message(.user, let text):
                guard let submission = PurchaseApprovalSubmission.parse(text) else { return nil }
                return (entry.id, submission)
            default:
                continue
            }
        }
        return nil
    }

    public var firstActiveOutputID: UUID? {
        guard let activePromptIndex else { return nil }
        return entries[activePromptIndex...].first { entry in
            switch entry.content {
            case .message(.assistant, _):
                showsMessage(entry)
            case .contextCompaction:
                true
            default:
                false
            }
        }?.id
    }

    fileprivate var activePromptID: UUID? {
        guard let activePromptIndex, entries.indices.contains(activePromptIndex) else { return nil }
        return entries[activePromptIndex].id
    }

    public var latestAssistantEntryID: UUID? {
        lastMessage(includingProgress: true)?.id
    }

    fileprivate struct LatestAssistantReply: Equatable, Sendable {
        let key: String
        let preview: String
        let timestamp: Date?
    }

    fileprivate var latestAssistantText: String? {
        lastMessage(includingProgress: false)?.assistantSummary
    }

    fileprivate var latestAssistantReply: LatestAssistantReply? {
        guard let last = entries.last(where: { $0.isConversationMessage }),
              let summary = last.assistantSummary,
              let preview = WorkspaceAttention.preview(summary) else {
            return nil
        }
        return LatestAssistantReply(key: last.messageID ?? preview, preview: preview, timestamp: last.timestamp)
    }

    fileprivate var latestConversationPreview: String? {
        for entry in entries.reversed() where entry.isConversationMessage {
            if let summary = entry.assistantSummary, let preview = WorkspaceAttention.preview(summary) {
                return preview
            }
            if case .message(.user, let text) = entry.content, let preview = WorkspaceAttention.preview(text) {
                return preview
            }
        }
        return nil
    }

    fileprivate var latestActivityTimestamp: Date? {
        cachedLatestActivityTimestamp
    }

    /// Timestamp of the first user prompt in the current unanswered turn, if any.
    fileprivate var pendingUserTurnTimestamp: Date? {
        var earliest: Date?
        for entry in entries.reversed() where entry.isConversationMessage {
            switch entry.content {
            case .message(.assistant, _):
                return earliest
            case .message(.user, _):
                if let timestamp = entry.timestamp { earliest = timestamp }
            default:
                continue
            }
        }
        return earliest
    }

    mutating func appendCachedMessage(id: UUID, messageID: String?, role: ChatRole, text: String,
                                      sender: String? = nil, timestamp: Date?) {
        let index = entries.count
        openMessage = nil
        if let messageID { messageIndices[messageID] = index }
        let resolvedSender: String?
        let resolvedText: String
        if role == .user {
            if let valid = SenderAttribution.validName(sender) {
                resolvedSender = valid
                resolvedText = text
            } else {
                let parsed = SenderAttribution.parse(text)
                resolvedSender = parsed.sender
                resolvedText = parsed.body
            }
        } else {
            resolvedSender = nil
            resolvedText = text
        }
        let isCronInvocation = role == .user && resolvedSender == nil && CronInvocation.parse(resolvedText) != nil
        if role == .user && !isCronInvocation { latestPromptIndex = index }
        var entry = ChatEntry(
            messageID: messageID,
            content: .message(role, resolvedText),
            sender: resolvedSender,
            receipt: role == .user && !isCronInvocation ? .delivered : nil,
            timestamp: timestamp
        )
        entry.id = id
        entries.append(entry)
        noteTimestamp(entry.timestamp)
        if role == .assistant, !resolvedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let latestPromptIndex, index > latestPromptIndex {
            markPromptSeen()
        }
    }

    mutating func appendCachedTool(id: UUID, activity: ToolActivity) {
        let index = entries.count
        openMessage = nil
        toolIndices[activity.id] = index
        var entry = ChatEntry(content: .tool(activity))
        entry.id = id
        entries.append(entry)
        noteTimestamp(entry.timestamp)
        if let latestPromptIndex, index > latestPromptIndex {
            markPromptSeen()
        }
    }

    mutating func appendCachedCompaction(id: UUID, compaction: ContextCompaction) {
        guard !completedCompactionIDs.contains(compaction.id) else { return }
        openMessage = nil
        completedCompactionIDs.insert(compaction.id)
        var entry = ChatEntry(content: .contextCompaction(compaction))
        entry.id = id
        entries.append(entry)
        noteTimestamp(entry.timestamp)
    }

    fileprivate func containsReplyPreview(_ preview: String) -> Bool {
        entries.reversed().contains { entry in
            guard !entry.isAssistantProgress, let text = entry.assistantSummary else { return false }
            return WorkspaceAttention.preview(text) == preview
        }
    }

    fileprivate mutating func adoptReplyPreview(_ preview: ChatEntry, complete: Bool, keepFullText: Bool = false) -> Bool {
        guard case .message(.assistant, let excerpt) = preview.content,
              let index = entries.lastIndex(where: { $0.isConversationMessage }),
              let text = entries[index].assistantSummary else { return false }
        if complete {
            guard text == excerpt || (keepFullText && text.unicodeScalars.count == 8192 && excerpt.hasPrefix(text)) else {
                return false
            }
            if keepFullText && text != excerpt { entries[index].content = preview.content }
        } else if WorkspaceAttention.preview(text) != excerpt { return false }
        entries[index].id = preview.id
        return true
    }

    fileprivate func displaying(_ preview: ChatEntry?) -> Transcript {
        guard let preview else { return self }
        var display = self
        if let latestPromptIndex { display.entries[latestPromptIndex].receipt = .seen }
        display.entries.append(preview)
        display.noteTimestamp(preview.timestamp)
        return display
    }

    private func matchesExistingConversationEntry(_ entry: ChatEntry) -> Bool {
        guard case .message(let recentRole, let recentText) = entry.content else { return false }
        let truncated = recentText.unicodeScalars.count == 8192
        return entries.contains { existing in
            guard !existing.isAssistantProgress, existing.photos == entry.photos,
                  existing.sender == entry.sender,
                  case .message(let existingRole, let existingText) = existing.content,
                  existingRole == recentRole else { return false }
            if existingText == recentText { return true }
            return truncated && existingText.hasPrefix(recentText)
        }
    }

    mutating func appendRecent(_ recent: Transcript, in sessionID: String) {
        // Recent history is a bounded list of messages that can overlap the cached tail.
        let anchor = recent.entries.lastIndex { entry in
            if let id = entry.messageID, messageIndices[id] != nil { return true }
            return matchesExistingConversationEntry(entry)
        }
        let afterAnchor = anchor.map { recent.entries.index(after: $0) } ?? recent.entries.startIndex
        let lastStoredRow = messageIndices.keys.compactMap(Int64.init).max()
        for entry in recent.entries[afterAnchor...] {
            guard case .message(let role, let text) = entry.content else { continue }
            if let id = entry.messageID {
                if messageIndices[id] != nil { continue }
                if let row = Int64(id), let lastStoredRow, row <= lastStoredRow { continue }
            }
            if matchesExistingConversationEntry(entry) { continue }
            openMessage = nil
            if !text.isEmpty || entry.photos.isEmpty {
                let messageIndex = entries.count
                openMessage = messageIndex
                if let id = entry.messageID { messageIndices[id] = messageIndex }
                let isCronInvocation = role == .user && entry.sender == nil && CronInvocation.parse(text) != nil
                if role == .user && !isCronInvocation { latestPromptIndex = messageIndex }
                entries.append(ChatEntry(messageID: entry.messageID, content: .message(role, text),
                                         sender: entry.sender, receipt: role == .user && !isCronInvocation ? .delivered : nil,
                                         timestamp: entry.timestamp))
                noteTimestamp(entry.timestamp)
                if role == .assistant, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let latestPromptIndex, messageIndex > latestPromptIndex {
                    markPromptSeen()
                }
            }
            for photo in entry.photos {
                apply(.photo(sessionID: sessionID, messageID: entry.messageID, role: role, photo: photo,
                             timestamp: entry.timestamp))
            }
        }
    }

    fileprivate mutating func preserveEntryIDs(from previous: Transcript) {
        var matched = Set<Int>()
        for (messageID, index) in messageIndices {
            guard let old = previous.messageIndices[messageID],
                  !entries[index].isAssistantProgress, !previous.entries[old].isAssistantProgress else { continue }
            entries[index].id = previous.entries[old].id
            if entries[index].timestamp == nil {
                entries[index].timestamp = previous.entries[old].timestamp
                noteTimestamp(previous.entries[old].timestamp)
            }
            matched.insert(index)
        }
        for (toolID, index) in toolIndices {
            if let old = previous.toolIndices[toolID] { entries[index].id = previous.entries[old].id }
        }
        var previousCompactions: [String: UUID] = [:]
        for entry in previous.entries {
            if case .contextCompaction(let compaction) = entry.content {
                previousCompactions[compaction.id] = entry.id
            }
        }
        for index in entries.indices {
            if case .contextCompaction(let compaction) = entries[index].content,
               let oldID = previousCompactions[compaction.id] {
                entries[index].id = oldID
            }
        }
        // Hermes replay and optimistic messages can omit IDs. Match equal rows in transcript order.
        let used = Set(entries.map(\.id))
        var available: [ChatEntry.MessageKey: [UUID]] = [:]
        for entry in previous.entries.reversed() where !used.contains(entry.id) {
            if let key = entry.messageKey { available[key, default: []].append(entry.id) }
        }
        for (index, entry) in entries.enumerated() where !matched.contains(index) {
            if let key = entry.messageKey, let old = available[key]?.popLast() { entries[index].id = old }
        }
    }

    private func lastMessage(includingProgress: Bool) -> ChatEntry? {
        guard let latest = entries.last(where: {
            if $0.isAssistantProgress {
                return includingProgress && visibleProgress.contains($0.id)
            }
            if case .message = $0.content { return true }
            return false
        }), case .message(.assistant, _) = latest.content else { return nil }
        return latest
    }

    public mutating func addPrompt(_ text: String, photos: [TranscriptPhoto] = [], sender: String? = nil) {
        openMessage = nil
        latestPromptIndex = entries.count
        activePromptIndex = entries.count
        let now = Date.now
        entries.append(ChatEntry(content: .message(.user, text), sender: SenderAttribution.validName(sender),
                                 photos: photos, timestamp: now))
        noteTimestamp(now)
    }

    fileprivate mutating func restorePhotos(from store: SentPhotoStore, in sessionID: String) {
        for index in entries.indices {
            guard case .message(.user, let text) = entries[index].content,
                  text.contains(ACPClient.photoReferencePrefix) else { continue }
            var lines = text.components(separatedBy: "\n")
            guard let reference = lines.firstIndex(where: {
                $0.hasPrefix(ACPClient.photoReferencePrefix) && $0.hasSuffix(ACPClient.photoReferenceSuffix)
                    && UUID(uuidString: String($0.dropFirst(ACPClient.photoReferencePrefix.count).dropLast())) != nil
            }), let id = UUID(uuidString: String(lines[reference].dropFirst(ACPClient.photoReferencePrefix.count).dropLast()))
            else { continue }
            if let message = store.read(id: id.uuidString, chat: sessionID) {
                entries[index].content = .message(.user, message.text)
                entries[index].photos = message.photos
            } else {
                lines.remove(at: reference)
                entries[index].content = .message(.user, lines.joined(separator: "\n"))
            }
        }
    }

    fileprivate mutating func addPairingReceipt(name: String, connected: Bool) {
        openMessage = nil
        entries.append(ChatEntry(content: .pairingReceipt(name: name, connected: connected)))
    }

    fileprivate mutating func addJobChange(_ card: JobCard) {
        openMessage = nil
        let now = Date.now
        entries.append(ChatEntry(content: .jobChange(card), timestamp: now))
        noteTimestamp(now)
    }

    fileprivate func hasRecentJobCard(for jobID: String, action: AgentJobChangeEventKind) -> Bool {
        let start = activePromptIndex ?? max(0, entries.count - 4)
        guard start < entries.count else { return false }
        for entry in entries[start...] {
            switch entry.content {
            case .jobChange(let card) where card.jobID == jobID && card.action == action:
                return true
            case .message(.assistant, let text) where text.contains("```job-card") && text.contains(jobID):
                return true
            default:
                continue
            }
        }
        return false
    }

    public var hasCompletedToolCalls: Bool {
        toolIndices.values.contains { $0 < (activePromptIndex ?? entries.endIndex) }
    }

    public func visibleEntries(showCompletedToolCalls: Bool) -> [ChatEntry] {
        let activeStart = activePromptIndex ?? entries.endIndex
        return entries.enumerated().compactMap { index, entry in
            if case .tool = entry.content, !showCompletedToolCalls || index >= activeStart { return nil }
            if !showsMessage(entry) { return nil }
            return entry
        }
    }

    private func showsMessage(_ entry: ChatEntry) -> Bool {
        !entry.isAssistantProgress || visibleProgress.contains(entry.id)
    }

    public var activeToolCalls: [ToolActivity] {
        guard let activePromptIndex else { return [] }
        return entries[activePromptIndex...].compactMap { entry in
            if case .tool(let activity) = entry.content { return activity }
            return nil
        }
    }

    fileprivate mutating func acknowledgePrompt() {
        guard let index = activePromptIndex, entries[index].receipt == nil else { return }
        entries[index].receipt = .delivered
    }

    fileprivate var hasUnseenPrompt: Bool {
        guard let latestPromptIndex else { return false }
        return entries[latestPromptIndex].receipt != .seen
    }

    fileprivate mutating func markPromptSeen() {
        guard let latestPromptIndex else { return }
        for index in stride(from: latestPromptIndex, through: entries.startIndex, by: -1) {
            guard case .message(let role, _) = entries[index].content else { continue }
            if role == .assistant { break }
            if entries[index].receipt == .seen { break }
            entries[index].receipt = .seen
        }
    }

    fileprivate mutating func beginObservedTurn() {
        activePromptIndex = entries.endIndex
    }

    fileprivate mutating func finishPrompt() {
        activePromptIndex = nil
        activeCompaction = nil
        visibleProgress.removeAll()
    }

    fileprivate mutating func closeOpenMessage() {
        openMessage = nil
    }

    fileprivate mutating func addSteering(_ text: String, photos: [TranscriptPhoto] = [], sender: String? = nil) {
        openMessage = nil
        latestPromptIndex = entries.count
        let now = Date.now
        entries.append(ChatEntry(content: .message(.user, text), sender: SenderAttribution.validName(sender),
                                 photos: photos, receipt: .delivered, timestamp: now))
        noteTimestamp(now)
    }

    public mutating func apply(_ event: ACPEvent) {
        switch event {
        case .message(_, let messageID, let role, let text, let timestamp):
            let index = messageID.flatMap { messageIndices[$0] } ?? (messageID == nil ? openMessage : nil)
            let messageIndex: Int
            if let index, case .message(let existingRole, var existing) = entries[index].content, existingRole == role {
                messageIndex = index
                // Release the array's reference to `existing` before appending so Swift mutates in-place (O(1) amortized).
                entries[index].content = .message(role, "")
                existing.append(text)
                if role == .user && entries[index].sender == nil {
                    let parsed = SenderAttribution.parse(existing)
                    entries[index].sender = parsed.sender
                    entries[index].content = .message(role, parsed.body)
                    if parsed.sender == nil && CronInvocation.parse(parsed.body) != nil {
                        entries[index].receipt = nil
                    }
                } else {
                    entries[index].content = .message(role, existing)
                }
                if entries[index].timestamp == nil {
                    entries[index].timestamp = timestamp
                    noteTimestamp(timestamp)
                }
            } else {
                messageIndex = entries.count
                openMessage = messageIndex
                if let messageID { messageIndices[messageID] = messageIndex }
                let parsed = role == .user ? SenderAttribution.parse(text) : ParsedSenderMessage(sender: nil, body: text)
                let isCronInvocation = role == .user && parsed.sender == nil && CronInvocation.parse(parsed.body) != nil
                if role == .user && !isCronInvocation { latestPromptIndex = messageIndex }
                entries.append(ChatEntry(messageID: messageID, content: .message(role, parsed.body),
                                         sender: parsed.sender,
                                         receipt: role == .user && !isCronInvocation ? .delivered : nil, timestamp: timestamp))
                noteTimestamp(timestamp)
            }
            if role == .assistant, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let latestPromptIndex, messageIndex > latestPromptIndex {
                markPromptSeen()
            }
        case .photo(_, let messageID, let role, let photo, let timestamp):
            if let messageID, let index = messageIndices[messageID],
               case .message(let existingRole, _) = entries[index].content, existingRole == role {
                if entries[index].timestamp == nil {
                    entries[index].timestamp = timestamp
                    noteTimestamp(timestamp)
                }
                if !entries[index].photos.contains(photo) { entries[index].photos.append(photo) }
            } else {
                let index = entries.count
                if let messageID { messageIndices[messageID] = index }
                if role == .user { latestPromptIndex = index }
                entries.append(ChatEntry(messageID: messageID, content: .message(role, ""), photos: [photo],
                                         receipt: role == .user ? .delivered : nil, timestamp: timestamp))
                noteTimestamp(timestamp)
            }
            // ID-less images are complete blocks. The next text chunk starts its own message.
            openMessage = nil
            if role == .assistant { markPromptSeen() }
        case .assistantProgress(_, let messageID, let text):
            let index = messageIndices[messageID] ?? entries.endIndex
            let entry = ChatEntry(messageID: messageID, content: .message(.assistant, text), isAssistantProgress: true)
            if index == entries.endIndex {
                messageIndices[messageID] = index
                entries.append(entry)
            } else {
                entries[index].content = entry.content
                entries[index].isAssistantProgress = true
            }
            openMessage = nil
            visibleProgress.insert(entries[index].id)
            if let latestPromptIndex, index > latestPromptIndex, !text.isEmpty { markPromptSeen() }
        case .contextCompaction(_, let compaction):
            guard !completedCompactionIDs.contains(compaction.id) else { return }
            openMessage = nil
            switch compaction.state {
            case .running:
                markPromptSeen()
                if activeCompaction?.id != compaction.id { activeCompaction = compaction }
            case .completed:
                let completed: ContextCompaction
                if let activeCompaction, activeCompaction.id == compaction.id {
                    completed = activeCompaction.merging(compaction)
                    self.activeCompaction = nil
                } else {
                    completed = compaction
                }
                completedCompactionIDs.insert(compaction.id)
                entries.append(ChatEntry(content: .contextCompaction(completed)))
            case .failed:
                if activeCompaction?.id == compaction.id { activeCompaction = nil }
                completedCompactionIDs.insert(compaction.id)
                entries.append(ChatEntry(content: .contextCompaction(compaction)))
            case .cancelled:
                if activeCompaction?.id == compaction.id { activeCompaction = nil }
            }
        case .tool(_, let activity):
            let toolIndex: Int
            if let index = toolIndices[activity.id], case .tool(let previous) = entries[index].content {
                toolIndex = index
                entries[index].content = .tool(ToolActivity(id: activity.id,
                    title: activity.title ?? previous.title, status: activity.status ?? previous.status))
            } else {
                toolIndex = entries.count
                openMessage = nil
                toolIndices[activity.id] = toolIndex
                entries.append(ChatEntry(content: .tool(activity)))
            }
            if let latestPromptIndex, toolIndex > latestPromptIndex { markPromptSeen() }
        case .agentActivity, .permission:
            markPromptSeen()
        case .plan(_, let steps):
            if !steps.isEmpty { markPromptSeen() }
        case .permissionClosed, .configOptions, .context, .subscriptionUsage, .jobsChanged, .turnActivity, .replyTimedOut:
            break
        }
    }
}

@MainActor
@Observable
public final class AgentChatModel {
    public let target: AgentTarget
    public private(set) var selectedID: String
    public private(set) var sessions: [SessionSummary] = []
    public private(set) var listError: String?
    public private(set) var refreshingList = false
    public private(set) var creatingChat = false
    private var chats: [String: ChatState] = [:]
    public private(set) var completedReplies: [String: CompletedReply] = [:]
    public private(set) var pendingApprovalSince: [String: Date] = [:]
    public private(set) var workingChats = Set<String>()
    public private(set) var queuedChats = Set<String>()
    public private(set) var sessionActivityDates: [String: Date] = [:]
    public private(set) var connectionPhase: ConnectionPhase = .idle {
        didSet {
            if case .connected = connectionPhase {
                hasConnectedOnce = true
            }
            if connectionPhase != .connecting {
                coordinatedConnectPending = false
            }
        }
    }
    @ObservationIgnored public private(set) var hasConnectedOnce = false
    @ObservationIgnored private var coordinatedConnectPending = false

    /// Whether a coordinated workspace connect still needs to call `warmUp()` on this model.
    /// Returns `true` when disconnected or when `markCoordinatedConnectPending()` moved a
    /// cold-open model into `.connecting` ahead of the shared host handshake before any
    /// actual `warmUp()` / `open()` started.
    public var needsWarmConnect: Bool {
        switch connectionPhase {
        case .connected:
            return false
        case .connecting:
            return coordinatedConnectPending
        case .idle, .reconnecting, .offline:
            return true
        }
    }
    public private(set) var lastSyncedAt: Date?
    public private(set) var localSender: String?
    public private(set) var jobsSnapshot: AgentJobsSnapshot?
    public private(set) var loadingJobs = false
    @ObservationIgnored private var recentLocalJobMutations: [String: ContinuousClock.Instant] = [:]
    private var newlyCreatedOpenClawKeys: [String: String] = [:]
    private var unlistedNewChats = Set<String>()
    @ObservationIgnored private var client: ACPClient?
    @ObservationIgnored public var alwaysSteer = false
    @ObservationIgnored private var makeClient: (@Sendable () -> ACPClient)?
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var connectionInUse = false
    @ObservationIgnored private var voiceConnectionInUse = false
    @ObservationIgnored private var sceneActive = true
    @ObservationIgnored private var autoReconnectActive = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectDelay: @Sendable (Int) -> Duration = ReconnectBackoff.delay(forAttempt:)
    @ObservationIgnored private var foregroundProbeTimeout: Duration?
    @ObservationIgnored private var idleTimeout: Duration?
    @ObservationIgnored private var idleDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var historyCache: ChatHistoryCache?
    @ObservationIgnored private var snapshotCache: WorkspaceSnapshotCache?
    @ObservationIgnored private var cachedHistorySnapshots: [String: ChatHistorySnapshot] = [:]
    @ObservationIgnored private var cachedHistoryModifiedAt: [String: Date] = [:]
    @ObservationIgnored private var hydratedHistoryCheckpoints: [String: ChatHistoryCheckpoint] = [:]
    @ObservationIgnored private var hydratedHistoryUpdateCounts: [String: Int] = [:]
    @ObservationIgnored private var loadedHistoryCheckpoints: [String: ChatHistoryCheckpoint] = [:]
    @ObservationIgnored private var loadedHistoryUpdateCounts: [String: Int] = [:]
    @ObservationIgnored private var persistedSnapshotTranscripts = Set<String>()
    private var cachedSessionMetadata: [String: CachedSessionSummary] = [:]
    @ObservationIgnored private var recentSideChats: @MainActor () -> [(id: String, title: String)] = { [] }
    @ObservationIgnored private var liveEventsDuringLoad: [String: [ACPEvent]] = [:]
    @ObservationIgnored private var nextTaskToken: UInt64 = 0
    @ObservationIgnored private var openings: [String: (token: UInt64, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var observedReconciliations: [String: (token: UInt64, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var liveReconciliations: [String: (token: UInt64, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var reconciledOrphanedPrompts = Set<String>()
    @ObservationIgnored private var catalogRefresh: (token: UInt64, maximumPages: Int?, client: ACPClient, task: Task<Void, Never>)?
    private var photoStore: SentPhotoStore { SentPhotoStore(workspace: target.id) }
    @ObservationIgnored private var attachmentDeliveries: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var prompts: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingDelta: (sessionID: String, messageID: String?, role: ChatRole, text: String, timestamp: Date?)?
    @ObservationIgnored private var lastDeltaFlush: ContinuousClock.Instant?
    @ObservationIgnored private var deltaFlushTask: Task<Void, Never>?

    public struct CompletedReply: Equatable, Sendable {
        public let date: Date
        public let preview: String
    }

    public struct ChatState {
        public fileprivate(set) var transcript = Transcript()
        fileprivate var provisionalTranscript: Transcript?
        fileprivate var notificationReply: (date: Date, entry: ChatEntry, complete: Bool)?
        public fileprivate(set) var permissions: [PermissionRequest] = []
        public fileprivate(set) var configOptions: [SessionConfigOption] = []
        fileprivate var reportedModelName: String?
        public fileprivate(set) var acceptsImages = false
        public fileprivate(set) var supportsDictation = false
        public fileprivate(set) var supportsAntigravityDictation = false
        public fileprivate(set) var supportsAntigravityCall = false
        fileprivate var supportsSteering = false
        public fileprivate(set) var supportsSteeringAttachments = false
        public fileprivate(set) var supportsUsage = false
        public fileprivate(set) var context: ContextUsage?
        fileprivate var subscriptionUsageByExecutor: [String: SubscriptionUsageSnapshot] = [:]
        fileprivate var contextRevision = 0
        public fileprivate(set) var compactionRevision = 0

        public func subscriptionUsage(forRuntime runtimeID: String? = nil) -> SubscriptionUsageSnapshot? {
            subscriptionUsageByExecutor[runtimeID ?? ""]
        }
        public fileprivate(set) var configuring = false
        public fileprivate(set) var configError: String?
        public fileprivate(set) var loading = false
        public fileprivate(set) var loaded = false
        public fileprivate(set) var connectionLost = false
        public fileprivate(set) var turnStartedAt: Date?
        fileprivate var preservedTurnStartedAt: Date?
        fileprivate var preservedSteerAdmissionID: String?
        fileprivate var turnStartIsAuthoritative = false
        fileprivate var submittingPrompt = false
        fileprivate var agentWorking = false
        fileprivate var steerAdmissionID: String?
        public fileprivate(set) var stopping = false
        fileprivate var preparingPrompt = false
        public fileprivate(set) var sendingAttachmentDraft = false
        public fileprivate(set) var steering = false
        public fileprivate(set) var steeringError: String?
        public fileprivate(set) var replyTimedOut = false
        public fileprivate(set) var uncertainFollowUp: String?
        public fileprivate(set) var queuedMessages: [QueuedChatMessage] = []
        public fileprivate(set) var sendingQueuedID: UUID?
        public fileprivate(set) var queuePaused = false
        public fileprivate(set) var error: String?
        public fileprivate(set) var notice: String?
        public fileprivate(set) var plan: [TurnPlanStep] = []

        public var working: Bool { submittingPrompt || agentWorking }
        fileprivate var availableHistory: Transcript { provisionalTranscript ?? transcript }
        public var displayTranscript: Transcript { availableHistory.displaying(notificationReply?.entry) }
        public var hasDisplayHistory: Bool { !availableHistory.entries.isEmpty || notificationReply != nil }
        public var canStop: Bool { submittingPrompt }
        public var canSteer: Bool { (submittingPrompt && supportsSteering) || steerAdmissionID != nil }

        public func canSteer(attachments: [ChatAttachment]) -> Bool {
            guard canSteer else { return false }
            if attachments.isEmpty { return true }
            let sendsImageBlocks = acceptsImages && attachments.contains { $0.imageMIMEType != nil }
            return !sendsImageBlocks || supportsSteeringAttachments
        }

        public var modelName: String? {
            configOptions.first { $0.category == .model }?.currentName ?? reportedModelName
        }
        public var hasConfigChoices: Bool { configOptions.contains { !$0.choices.isEmpty } }

        fileprivate var contextModel: String? {
            configOptions.first { $0.category == .model }?.currentValue ?? reportedModelName
        }

        fileprivate mutating func setConfiguration(_ options: [SessionConfigOption], preservingContext: Bool = false) {
            let previousModel = contextModel
            configOptions = options
            if !preservingContext, previousModel != nil, previousModel != contextModel { context = nil }
        }

        fileprivate func inferredPendingTurnStart(now: Date = .now) -> Date? {
            guard let candidate = availableHistory.pendingUserTurnTimestamp else { return nil }
            let age = now.timeIntervalSince(candidate)
            guard age >= -60 && age <= 86_400 else { return nil }
            return min(candidate, now)
        }

        fileprivate mutating func receive(_ event: ACPEvent, replaying: Bool = false, localSender: String? = nil) {
            switch event {
            case .turnActivity(_, let active, let admissionID, let startedAt):
                let wasWorking = working
                agentWorking = active
                steerAdmissionID = admissionID
                if working {
                    if let startedAt {
                        let clamped = min(startedAt, .now)
                        turnStartedAt = clamped
                        preservedTurnStartedAt = clamped
                        preservedSteerAdmissionID = admissionID
                        turnStartIsAuthoritative = true
                    } else if !wasWorking {
                        let restored: Date?
                        if let preserved = preservedTurnStartedAt,
                           admissionID == nil || preservedSteerAdmissionID == nil || preservedSteerAdmissionID == admissionID {
                            restored = preserved
                        } else {
                            restored = inferredPendingTurnStart()
                        }
                        let resolved = min(restored ?? .now, .now)
                        turnStartedAt = resolved
                        preservedTurnStartedAt = resolved
                        preservedSteerAdmissionID = admissionID
                        turnStartIsAuthoritative = false
                    }
                    guard !wasWorking else { return }
                    guard !replaying else { return }
                    replyTimedOut = false
                    uncertainFollowUp = nil
                    transcript.beginObservedTurn()
                } else {
                    turnStartedAt = nil
                    preservedTurnStartedAt = nil
                    preservedSteerAdmissionID = nil
                    turnStartIsAuthoritative = false
                    guard wasWorking else { return }
                    transcript.finishPrompt()
                }
            case .replyTimedOut:
                replyTimedOut = true
                queuePaused = !queuedMessages.isEmpty
            case .message(_, _, .user, let text, _) where !replaying && submittingPrompt
                && SenderAttribution.isLocalSender(SenderAttribution.parse(text).sender, localSender: localSender):
                transcript.acknowledgePrompt()
            case .photo(_, _, .user, _, _) where !replaying && submittingPrompt:
                transcript.acknowledgePrompt()
            case .assistantProgress where !working:
                break
            case .assistantProgress:
                transcript.apply(event)
            case .contextCompaction(_, let compaction):
                transcript.apply(event)
                if !replaying && compaction.isCompleted {
                    context = nil
                    contextRevision += 1
                    compactionRevision += 1
                }
            case .message, .photo, .tool, .agentActivity:
                transcript.apply(event)
            case .plan(_, let steps):
                transcript.apply(event)
                plan = steps
            case .configOptions(_, let options):
                setConfiguration(options)
            case .context(_, let usage):
                context = usage
                contextRevision += 1
            case .subscriptionUsage(_, let runtimeID, let snapshot):
                subscriptionUsageByExecutor[runtimeID ?? ""] = snapshot
            case .jobsChanged:
                break
            case .permission(let request):
                transcript.apply(event)
                permissions.append(request)
            case .permissionClosed(_, let id):
                permissions.removeAll { $0.id == id }
            }
        }
    }

    public init(target: AgentTarget, client: ACPClient, snapshotCache: WorkspaceSnapshotCache? = nil,
                initialLocalSender: String? = nil) {
        self.target = target
        self.client = client
        self.snapshotCache = snapshotCache
        self.localSender = SenderAttribution.validName(initialLocalSender)
        selectedID = target.mainSessionID
        hydrateFromSnapshotCache()
    }

    public init(target: AgentTarget, idleTimeout: Duration = .seconds(3_600), historyCache: ChatHistoryCache? = nil,
                snapshotCache: WorkspaceSnapshotCache? = nil,
                initialLocalSender: String? = nil,
                reconnectDelay: @escaping @Sendable (Int) -> Duration = ReconnectBackoff.delay(forAttempt:),
                foregroundProbeTimeout: Duration? = nil,
                recentSideChats: @escaping @MainActor () -> [(id: String, title: String)] = { [] },
                connect: @escaping @Sendable () -> ACPClient) {
        self.target = target
        selectedID = target.mainSessionID
        self.idleTimeout = idleTimeout
        self.historyCache = historyCache
        self.snapshotCache = snapshotCache
        self.localSender = SenderAttribution.validName(initialLocalSender)
        self.reconnectDelay = reconnectDelay
        self.foregroundProbeTimeout = foregroundProbeTimeout
        self.recentSideChats = recentSideChats
        makeClient = connect
        hydrateFromSnapshotCache()
    }

    public init(target: AgentTarget, unavailable message: String, initialLocalSender: String? = nil) {
        self.target = target
        selectedID = target.mainSessionID
        self.localSender = SenderAttribution.validName(initialLocalSender)
        client = nil
        connectionPhase = .offline(message)
        chats[selectedID, default: ChatState()].error = message
    }

    deinit {
        observer?.cancel()
        idleTask?.cancel()
        reconnectTask?.cancel()
    }

    public var selected: ChatState { state(for: selectedID) }

    public func state(for sessionID: String) -> ChatState { chats[sessionID] ?? ChatState() }

    public func isWorking(_ sessionID: String) -> Bool {
        chats[sessionID]?.working == true
    }

    public func containsReplyPreview(_ text: String, in sessionID: String) -> Bool {
        chats[sessionID]?.availableHistory.containsReplyPreview(text) == true
    }

    public func removeCachedHistory() {
        historyCache?.removeWorkspace()
        historyCache = nil
        cachedHistorySnapshots.removeAll()
        cachedHistoryModifiedAt.removeAll()
        hydratedHistoryCheckpoints.removeAll()
        hydratedHistoryUpdateCounts.removeAll()
        loadedHistoryCheckpoints.removeAll()
        loadedHistoryUpdateCounts.removeAll()
        persistedSnapshotTranscripts.removeAll()
        snapshotCache?.removeWorkspace()
        cachedSessionMetadata.removeAll()
    }

    private func evictCachedHistory(for sessionID: String) {
        cachedHistorySnapshots.removeValue(forKey: sessionID)
        cachedHistoryModifiedAt.removeValue(forKey: sessionID)
        hydratedHistoryCheckpoints.removeValue(forKey: sessionID)
        hydratedHistoryUpdateCounts.removeValue(forKey: sessionID)
        loadedHistoryCheckpoints.removeValue(forKey: sessionID)
        loadedHistoryUpdateCounts.removeValue(forKey: sessionID)
        historyCache?.remove(sessionID)
    }

    public func cachedPreview(for sessionID: String) -> String? {
        if let preview = chats[sessionID]?.availableHistory.latestConversationPreview {
            return preview
        }
        if let preview = completedReplies[sessionID]?.preview {
            return preview
        }
        if let preview = cachedSessionMetadata[sessionID]?.lastMessagePreview {
            return preview
        }
        return nil
    }

    public func lastActivityDate(for sessionID: String) -> Date? {
        let liveDate = sessionActivityDates[sessionID]
        let sessionDate = sessions.first(where: { $0.id == sessionID })?.updatedAt
        let replyDate = completedReplies[sessionID]?.date
        if let authoritative = [liveDate, sessionDate, replyDate].compactMap(\.self).max() {
            return authoritative
        }
        return cachedSessionMetadata[sessionID]?.lastActivityAt
    }

    public func latestAssistantReplyInfo(for sessionID: String) -> (key: String, preview: String, date: Date?)? {
        guard let reply = chats[sessionID]?.availableHistory.latestAssistantReply else { return nil }
        let date = reply.timestamp ?? lastActivityDate(for: sessionID)
        return (key: reply.key, preview: reply.preview, date: date)
    }

    public func setSceneActive(_ active: Bool) {
        sceneActive = active
        if !active {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
    }

    public func warmUp() async {
        guard !Task.isCancelled else { return }
        coordinatedConnectPending = false
        hydrateCachedTranscript(for: target.mainSessionID)
        if selectedID != target.mainSessionID {
            hydrateCachedTranscript(for: selectedID)
        }
        autoReconnectActive = true
        reconnectTask?.cancel()
        reconnectTask = nil
        if !connectionPhase.isConnected {
            connectionPhase = reconnectAttempt > 0 ? .reconnecting(attempt: reconnectAttempt) : .connecting
        }
        guard let client = connectIfNeeded() else {
            connectionPhase = .offline(selected.error)
            return
        }
        let pipelinesInit = await client.supportsInitializationPipelining()
        if !pipelinesInit {
            do {
                try await client.warmInitialize()
            } catch {
                guard self.client === client else { return }
                if !Task.isCancelled {
                    let message = error.localizedDescription
                    chats[target.mainSessionID, default: ChatState()].error = message
                    if makeClient != nil {
                        observer?.cancel()
                        clearConnection(expired: false, reason: message)
                        await client.close()
                        if sceneActive { scheduleAutoReconnect() }
                    } else {
                        connectionPhase = .offline(message)
                    }
                }
                return
            }
        }
        guard self.client === client, !Task.isCancelled else { return }
        // Prioritize the chat the user is currently viewing so it finishes loading without
        // contending against background session-list queries on the same stdio pipe.
        let primaryID: String =
            selectedID != target.mainSessionID && (listsChat(selectedID) || hasCachedSnapshot(for: selectedID))
            ? selectedID
            : target.mainSessionID
        await beginOpening(primaryID)?.value
        guard self.client === client, !Task.isCancelled else { return }
        if chats[primaryID]?.loaded == true {
            reconnectAttempt = 0
            connectionPhase = .connected
            lastSyncedAt = .now
            // Load the main chat (if a side chat was primary) and refresh the thread catalog
            // in the background after the active chat is already live.
            let secondaryMainID = primaryID != target.mainSessionID ? target.mainSessionID : nil
            Task { [weak self] in
                guard let self, self.client === client, !Task.isCancelled else { return }
                if let secondaryMainID {
                    await self.beginOpening(secondaryMainID)?.value
                }
                guard self.client === client, !Task.isCancelled else { return }
                await self.refreshSessions(maximumPages: 2)
            }
        } else {
            let reason = chats[primaryID]?.error ?? chats[target.mainSessionID]?.error ?? listError
            connectionPhase = .offline(reason)
            if makeClient != nil, sceneActive { scheduleAutoReconnect() }
        }
    }

    public func confirmHostAlive(refreshCatalog: Bool) async {
        guard !Task.isCancelled else { return }
        sceneActive = true
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        if let existing = client, connectionPhase.isConnected {
            if chats[selectedID]?.loaded != true {
                await open(selectedID)
            }
            let workingLoaded = chats.compactMap { id, chat in
                chat.loaded && chat.working ? id : nil
            }
            for sessionID in workingLoaded {
                guard self.client === existing, !Task.isCancelled else { return }
                await reconcileLoadedSession(sessionID, force: true)
            }
            if refreshCatalog || sessions.isEmpty {
                Task { [weak self] in
                    guard let self, self.client === existing, !Task.isCancelled else { return }
                    await self.refreshSessions(maximumPages: 2)
                }
            }
            return
        }
        await warmUp()
    }

    public func handleForegroundWakeup(_ kind: AppWakeupKind) async {
        guard !Task.isCancelled else { return }
        sceneActive = true
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        // Match T3 Code's mobile resume strategy: probe an existing socket first instead of
        // blindly tearing down a warm SSH/Hermes session. A socket that answers has delivered
        // every earlier update; a socket that fails or times out is recycled immediately.
        if let existing = client {
            let probeTimeout: Duration = foregroundProbeTimeout ?? (kind == .reconnect ? .milliseconds(500) : .milliseconds(850))
            let alive = await existing.probeLiveness(timeout: probeTimeout)
            guard self.client === existing, !Task.isCancelled else { return }
            if alive {
                connectionPhase = .connected
                if chats[selectedID]?.loaded != true {
                    await open(selectedID)
                }
                let workingLoaded = chats.compactMap { id, chat in
                    chat.loaded && chat.working ? id : nil
                }
                for sessionID in workingLoaded {
                    guard self.client === existing, !Task.isCancelled else { return }
                    await reconcileLoadedSession(sessionID, force: true)
                }
                if kind == .reconnect || sessions.isEmpty {
                    Task { [weak self] in
                        guard let self, self.client === existing, !Task.isCancelled else { return }
                        await self.refreshSessions(maximumPages: 2)
                    }
                }
                return
            }
            if makeClient != nil {
                await recycleConnectionAndClose()
                await warmUp()
            } else {
                clearConnection(expired: false)
            }
            return
        }
        if makeClient != nil {
            await warmUp()
        }
    }

    public func handleNetworkRestored() async {
        guard !Task.isCancelled else { return }
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        switch connectionPhase {
        case .offline, .reconnecting:
            await reconnectNow()
        case .connecting where coordinatedConnectPending && makeClient != nil:
            await reconnectNow()
        case .idle where makeClient != nil && (connectionInUse || autoReconnectActive):
            await reconnectNow()
        case .idle, .connecting, .connected:
            break
        }
    }

    /// Mark a never-connected model as connecting (or a previously connected model as reconnecting)
    /// before an externally coordinated host handshake starts, preventing competing view-driven opens
    /// without falsely labeling a fresh cold launch as "Reconnecting…".
    public func markCoordinatedConnectPending() {
        reconnectTask?.cancel()
        reconnectTask = nil
        autoReconnectActive = true
        if !connectionPhase.isConnected {
            let canMarkPending: Bool
            switch connectionPhase {
            case .idle, .offline:
                canMarkPending = true
            case .connecting:
                canMarkPending = coordinatedConnectPending
            case .reconnecting, .connected:
                canMarkPending = false
            }
            connectionPhase = (hasConnectedOnce || reconnectAttempt > 0)
                ? .reconnecting(attempt: max(1, reconnectAttempt))
                : .connecting
            if canMarkPending && connectionPhase == .connecting {
                coordinatedConnectPending = true
            }
        }
    }

    /// Mark a disconnected model as reconnecting before an externally coordinated host
    /// handshake (`probeOrReplace`) starts so view-driven `open()` hooks (`disconnectedChat`)
    /// cannot open a competing channel that gets cancelled milliseconds later.
    /// Live `.connected` models stay untouched so healthy sockets never flicker.
    public func markCoordinatedReconnectPending() {
        reconnectTask?.cancel()
        reconnectTask = nil
        autoReconnectActive = true
        if !connectionPhase.isConnected {
            connectionPhase = .reconnecting(attempt: max(1, reconnectAttempt))
        }
    }

    /// Prepare for an externally coordinated host reconnect (e.g. shared SSH mux rebuild)
    /// without opening a channel yet, preventing view-driven `open()` races from consuming
    /// a warm daemon worker right before `warmUp()` runs.
    public func prepareForHostReconnect() {
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        autoReconnectActive = true
        if makeClient != nil {
            recycleConnection()
        }
        connectionPhase = .reconnecting(attempt: 1)
    }

    public func reconnectNow() async {
        guard !Task.isCancelled else { return }
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        autoReconnectActive = true
        if makeClient != nil {
            await recycleConnectionAndClose()
        }
        await warmUp()
    }

    private func takeTaskToken() -> UInt64 {
        nextTaskToken &+= 1
        return nextTaskToken
    }

    public func disconnect() {
        autoReconnectActive = false
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        for entry in openings.values { entry.task.cancel() }
        openings.removeAll()
        catalogRefresh?.task.cancel()
        catalogRefresh = nil
        refreshingList = false
        for entry in observedReconciliations.values { entry.task.cancel() }
        observedReconciliations.removeAll()
        for entry in liveReconciliations.values { entry.task.cancel() }
        liveReconciliations.removeAll()
        observer?.cancel()
        let previous = client
        clearConnection(expired: true)
        if let previous { Task { await previous.close() } }
    }

    public func title(for sessionID: String) -> String {
        sessionID == target.mainSessionID ? "Main Chat" :
            sessions.first { $0.id == sessionID }?.title ?? "Untitled chat"
    }
    public var mainActivity: String? {
        guard let main = chats[target.mainSessionID] else { return nil }
        if !main.permissions.isEmpty { return "Needs approval" }
        if main.working { return "Working" }
        return nil
    }
    public var title: String { title(for: selectedID) }

    public func selectMain() { selectedID = target.mainSessionID }

    public func showMain() async { await open(target.mainSessionID) }

    public func setConnectionInUse(_ inUse: Bool) {
        guard inUse != connectionInUse else { return }
        // The timer may not have run while iOS suspended the app.
        if inUse { expireIdleConnection() }
        connectionInUse = inUse
        scheduleIdleExpiration()
    }

    public func isLoaded(_ sessionID: String) -> Bool { chats[sessionID]?.loaded == true }

    public func recentMessages(in sessionID: String) -> [ChatEntry] {
        Array(chats[sessionID]?.transcript.entries.suffix(16) ?? [])
    }

    public func messageCount(in sessionID: String) -> Int {
        chats[sessionID]?.transcript.entries.count { $0.isConversationMessage } ?? 0
    }

    public func setVoiceConnectionInUse(_ inUse: Bool) {
        voiceConnectionInUse = inUse
        scheduleIdleExpiration()
    }

    public func loadSubscriptionUsage(sessionID: String? = nil, runtimeID: String? = nil) async throws -> SubscriptionUsageSnapshot {
        let targetSession = sessionID ?? selectedID
        guard let client = connectIfNeeded() else {
            throw ACPError.disconnected
        }
        let snapshot = try await client.subscriptionUsage(sessionID: targetSession, runtimeID: runtimeID)
        if self.client === client {
            chats[targetSession]?.subscriptionUsageByExecutor[runtimeID ?? ""] = snapshot
        }
        return snapshot
    }

    public var jobs: [AgentJob] { jobsSnapshot?.jobs ?? [] }

    public var activeJobsCount: Int { jobsSnapshot?.activeCount ?? 0 }

    public func loadJobs() async throws -> AgentJobsSnapshot {
        guard let client = connectIfNeeded() else {
            throw ACPError.disconnected
        }
        loadingJobs = true
        defer { loadingJobs = false }
        let snapshot = try await client.listJobs()
        if self.client === client {
            jobsSnapshot = snapshot
        }
        return snapshot
    }

    public func mutateJob(_ jobID: String, action: AgentJobMutationAction) async throws -> AgentJobsSnapshot {
        guard let client = connectIfNeeded() else {
            throw ACPError.disconnected
        }
        recentLocalJobMutations[jobID] = ContinuousClock.now + .seconds(4)
        let snapshot = try await client.mutateJob(jobID: jobID, action: action)
        if self.client === client {
            jobsSnapshot = snapshot
        }
        return snapshot
    }

    private func handleJobsChanged(_ snapshot: AgentJobsSnapshot, events: [AgentJobChangeEvent]) {
        jobsSnapshot = snapshot
        let now = ContinuousClock.now
        recentLocalJobMutations = recentLocalJobMutations.filter { $0.value > now }
        guard !events.isEmpty else { return }
        let targetSessionID = workingChats.first ?? selectedID
        guard chats[targetSessionID]?.loaded == true else { return }
        for event in events {
            if recentLocalJobMutations[event.job.id] != nil { continue }
            if chats[targetSessionID]?.transcript.hasRecentJobCard(for: event.job.id, action: event.event) == true {
                continue
            }
            chats[targetSessionID]?.transcript.addJobChange(event.asJobCard())
            loadedHistoryCheckpoints.removeValue(forKey: targetSessionID)
            loadedHistoryUpdateCounts.removeValue(forKey: targetSessionID)
        }
    }

    public func preloadMain() async {
        await beginOpening(target.mainSessionID)?.value
    }

    public func prepareToOpen(_ sessionID: String) {
        guard makeClient != nil else { return }
        hydrateCachedTranscript(for: sessionID)
        guard sessionID == target.mainSessionID || listsChat(sessionID) || hasCachedSnapshot(for: sessionID) else { return }
        _ = beginOpening(sessionID)
    }

    public func preloadReplyPreview(_ text: String, receivedAt: Date, in sessionID: String, complete: Bool = false) {
        guard let historyCache, chats[sessionID]?.loaded != true,
              receivedAt > (historyCache.modifiedAt(sessionID) ?? .distantPast) else { return }
        let previous = chats[sessionID]?.notificationReply
        if let previous, receivedAt < previous.date || (receivedAt == previous.date && (!complete || previous.complete)) { return }
        if chats[sessionID]?.hasDisplayHistory != true, let cached = historyCache.read(sessionID) {
            showCachedHistory(cached, in: sessionID)
        }
        let history = chats[sessionID]?.availableHistory ?? Transcript()
        guard complete || (!history.entries.isEmpty && !history.containsReplyPreview(text)) else { return }
        var entry = ChatEntry(content: .message(.assistant, text), timestamp: receivedAt)
        if let previous, previous.date == receivedAt { entry.id = previous.entry.id }
        chats[sessionID, default: ChatState()].notificationReply = (receivedAt, entry, complete)
        let existing = cachedSessionMetadata[sessionID]
        let session = sessions.first { $0.id == sessionID }
        let title = session?.title
            ?? (sessionID == target.mainSessionID ? "Main Chat" : existing?.title ?? "Untitled chat")
        cachedSessionMetadata[sessionID] = CachedSessionSummary(
            id: sessionID,
            title: title,
            cwd: session?.cwd ?? existing?.cwd ?? target.cwd,
            nativeSessionKey: session?.nativeSessionKey ?? existing?.nativeSessionKey,
            lastActivityAt: max(receivedAt, existing?.lastActivityAt ?? .distantPast),
            lastMessagePreview: WorkspaceAttention.preview(text) ?? existing?.lastMessagePreview
        )
    }

    public func open(_ sessionID: String) async {
        if makeClient != nil, sessionID != target.mainSessionID, !listsChat(sessionID), !hasCachedSnapshot(for: sessionID) { return }
        hydrateCachedTranscript(for: sessionID)
        selectedID = sessionID
        if let opening = beginOpening(sessionID) {
            await opening.value
        } else if chats[sessionID]?.loaded == true, chats[sessionID]?.working == true {
            await reconcileLoadedSession(sessionID)
        }
    }

    public func openSavedChat(_ sessionID: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        let known = sessionID == target.mainSessionID || listsChat(sessionID) || hasCachedSnapshot(for: sessionID)
        if known {
            hydrateCachedTranscript(for: sessionID)
            selectedID = sessionID
            guard connectIfNeeded() != nil else { return false }
            let loadTask = beginOpening(sessionID)
            if !listsChat(sessionID) {
                Task { await self.refreshSessions() }
            }
            if let loadTask {
                await loadTask.value
            } else if chats[sessionID]?.loaded == true, chats[sessionID]?.working == true {
                await reconcileLoadedSession(sessionID)
            }
            if chats[sessionID]?.loaded == true { return true }
            guard !Task.isCancelled else { return false }
            await refreshSessions()
            guard !Task.isCancelled, listsChat(sessionID) else { return false }
            await beginOpening(sessionID)?.value
            return chats[sessionID]?.loaded == true
        }
        // Adopt an in-flight catalog connection, or keep the one used to look up this chat.
        guard connectIfNeeded() != nil else { return false }
        await refreshSessions()
        guard !Task.isCancelled, listsChat(sessionID) else { return false }
        await open(sessionID)
        return chats[sessionID]?.loaded == true
    }

    private func listsChat(_ sessionID: String) -> Bool {
        sessions.contains { $0.id == sessionID && (makeClient == nil || $0.cwd == target.cwd) }
    }

    private func hasCachedSnapshot(for sessionID: String) -> Bool {
        if chats[sessionID]?.hasDisplayHistory == true { return true }
        if cachedSessionMetadata[sessionID] != nil { return true }
        if cachedHistorySnapshots[sessionID] != nil || cachedHistoryModifiedAt[sessionID] != nil { return true }
        if snapshotCache?.hasTranscript(for: sessionID) == true { return true }
        if historyCache?.modifiedAt(sessionID) != nil { return true }
        return false
    }

    private var hasActiveWorkOrApprovals: Bool {
        creatingChat || chats.values.contains {
            $0.working || $0.preparingPrompt || $0.steering || $0.configuring || !$0.permissions.isEmpty
        }
    }

    private func hydrateFromSnapshotCache() {
        guard let snapshotCache else { return }
        if let shell = snapshotCache.loadShell() {
            let scoped = makeClient == nil
                ? shell.sessions
                : shell.sessions.filter { $0.cwd == target.cwd || $0.cwd == nil }
            sessions = scoped.map(\.sessionSummary)
            cachedSessionMetadata = Dictionary(uniqueKeysWithValues: shell.sessions.map { ($0.id, $0) })
            lastSyncedAt = shell.updatedAt
            if localSender == nil, let cachedSender = shell.localSender {
                localSender = cachedSender
            }
            if !shell.lastConfigOptions.isEmpty || shell.lastModelName != nil {
                var main = chats[target.mainSessionID] ?? ChatState()
                if !shell.lastConfigOptions.isEmpty { main.configOptions = shell.lastConfigOptions }
                if let modelName = shell.lastModelName { main.reportedModelName = modelName }
                chats[target.mainSessionID] = main
            }
        }
        hydrateCachedTranscript(for: target.mainSessionID)
    }

    private func readCachedHistory(_ sessionID: String) -> ChatHistorySnapshot? {
        if let existing = cachedHistorySnapshots[sessionID] {
            return existing
        }
        guard let loaded = historyCache?.read(sessionID) else { return nil }
        cachedHistorySnapshots[sessionID] = loaded
        return loaded
    }

    private func readCachedHistoryAsync(_ sessionID: String) async -> ChatHistorySnapshot? {
        if let existing = cachedHistorySnapshots[sessionID] {
            return existing
        }
        guard let historyCache else { return nil }
        guard let loaded = await historyCache.readAsync(sessionID) else { return nil }
        if cachedHistorySnapshots[sessionID] == nil {
            cachedHistorySnapshots[sessionID] = loaded.snapshot
        }
        if let modifiedAt = loaded.modifiedAt, cachedHistoryModifiedAt[sessionID] == nil {
            cachedHistoryModifiedAt[sessionID] = modifiedAt
        }
        return cachedHistorySnapshots[sessionID]
    }

    private func hydrateCachedTranscript(for sessionID: String) {
        guard chats[sessionID]?.loaded != true, chats[sessionID]?.hasDisplayHistory != true else { return }
        let fastDate = cachedHistoryModifiedAt[sessionID] ?? historyCache?.modifiedAt(sessionID)
        let snapshotDate = snapshotCache?.transcriptModifiedAt(for: sessionID)

        if fastDate != nil && (snapshotDate == nil || (fastDate ?? .distantPast) >= (snapshotDate ?? .distantPast)) {
            if let fastHistory = readCachedHistory(sessionID) {
                showCachedHistory(fastHistory, in: sessionID)
                return
            }
            if let snapshot = snapshotCache?.loadTranscript(for: sessionID) {
                showSnapshotTranscript(snapshot, in: sessionID)
            }
            return
        }

        if let snapshot = snapshotCache?.loadTranscript(for: sessionID) {
            showSnapshotTranscript(snapshot, in: sessionID)
            return
        }
        if let fastHistory = readCachedHistory(sessionID) {
            showCachedHistory(fastHistory, in: sessionID)
        }
    }

    /// Hydrates a cached transcript without blocking `@MainActor` on `ioQueue.sync`,
    /// reusing already-loaded fast-history snapshot/timestamp metadata whenever available.
    private func hydrateCachedTranscriptAsync(
        for sessionID: String,
        preloadedHistory: ChatHistorySnapshot? = nil,
        preloadedHistoryDate: Date? = nil
    ) async {
        guard chats[sessionID]?.loaded != true, chats[sessionID]?.hasDisplayHistory != true else { return }
        var fastHistory = preloadedHistory ?? cachedHistorySnapshots[sessionID]
        var fastDate = preloadedHistoryDate ?? cachedHistoryModifiedAt[sessionID]
        if fastHistory == nil, let historyCache {
            if let loaded = await historyCache.readAsync(sessionID) {
                if cachedHistorySnapshots[sessionID] == nil {
                    cachedHistorySnapshots[sessionID] = loaded.snapshot
                }
                if let modifiedAt = loaded.modifiedAt, cachedHistoryModifiedAt[sessionID] == nil {
                    cachedHistoryModifiedAt[sessionID] = modifiedAt
                }
                fastHistory = cachedHistorySnapshots[sessionID]
                fastDate = fastDate ?? loaded.modifiedAt
            }
        } else if fastDate == nil, let historyCache {
            if let modifiedAt = await historyCache.modifiedAtAsync(sessionID) {
                cachedHistoryModifiedAt[sessionID] = modifiedAt
                fastDate = modifiedAt
            }
        }

        let snapshotDate: Date?
        if let snapshotCache {
            snapshotDate = await snapshotCache.transcriptModifiedAtAsync(for: sessionID)
        } else {
            snapshotDate = nil
        }

        guard !Task.isCancelled, chats[sessionID]?.loaded != true, chats[sessionID]?.hasDisplayHistory != true else {
            return
        }

        if fastHistory != nil && (snapshotDate == nil || (fastDate ?? .distantPast) >= (snapshotDate ?? .distantPast)) {
            if let fastHistory {
                showCachedHistory(fastHistory, in: sessionID)
                return
            }
        }

        if let snapshotCache, let loadedSnapshot = await snapshotCache.loadTranscriptAsync(for: sessionID) {
            guard !Task.isCancelled, chats[sessionID]?.loaded != true, chats[sessionID]?.hasDisplayHistory != true else {
                return
            }
            showSnapshotTranscript(loadedSnapshot.snapshot, in: sessionID)
            return
        }

        if let fastHistory {
            showCachedHistory(fastHistory, in: sessionID)
        }
    }

    private func showSnapshotTranscript(_ snapshot: CachedChatTranscript, in sessionID: String) {
        var transcript = snapshot.makeTranscript()
        guard !transcript.entries.isEmpty else { return }
        transcript.restorePhotos(from: photoStore, in: sessionID)
        hydratedHistoryCheckpoints.removeValue(forKey: sessionID)
        hydratedHistoryUpdateCounts.removeValue(forKey: sessionID)
        persistedSnapshotTranscripts.insert(sessionID)
        chats[sessionID, default: ChatState()].provisionalTranscript = transcript
        recordActivityDate(sessionID)
    }

    private func persistTranscriptSnapshot(for sessionID: String, savedAt: Date = .now) {
        guard let snapshotCache, let chat = chats[sessionID] else { return }
        let transcript = chat.transcript
        guard !transcript.entries.isEmpty else { return }
        snapshotCache.saveTranscript(transcript, for: sessionID, savedAt: savedAt)
        persistedSnapshotTranscripts.insert(sessionID)
        let existing = cachedSessionMetadata[sessionID]
        let session = sessions.first { $0.id == sessionID }
        let title = session?.title
            ?? (sessionID == target.mainSessionID ? "Main Chat" : existing?.title ?? "Untitled chat")
        let cwd = session?.cwd ?? existing?.cwd ?? target.cwd
        let nativeKey = session?.nativeSessionKey ?? existing?.nativeSessionKey
        let preview = transcript.latestConversationPreview
            ?? completedReplies[sessionID]?.preview
            ?? existing?.lastMessagePreview
        let previewChanged = preview != nil && existing?.lastMessagePreview != nil && preview != existing?.lastMessagePreview
        let serverDate = [
            transcript.latestActivityTimestamp,
            session?.updatedAt,
            completedReplies[sessionID]?.date
        ].compactMap(\.self).max()
        let activityDate = serverDate ?? (previewChanged ? savedAt : existing?.lastActivityAt) ?? savedAt
        cachedSessionMetadata[sessionID] = CachedSessionSummary(
            id: sessionID,
            title: title,
            cwd: cwd,
            nativeSessionKey: nativeKey,
            lastActivityAt: activityDate,
            lastMessagePreview: preview
        )
    }

    private func persistShellSnapshot() {
        guard let snapshotCache else { return }
        let cachedSessions: [CachedSessionSummary] = sessions.map { session in
            let existing = cachedSessionMetadata[session.id]
            let liveChat = chats[session.id]
            let serverDate = [
                liveChat?.availableHistory.latestActivityTimestamp,
                session.updatedAt,
                completedReplies[session.id]?.date
            ].compactMap(\.self).max()
            let activityDate = serverDate ?? existing?.lastActivityAt
            let preview = liveChat?.availableHistory.latestConversationPreview
                ?? completedReplies[session.id]?.preview
                ?? existing?.lastMessagePreview
            let summary = CachedSessionSummary(
                id: session.id,
                title: session.title,
                cwd: session.cwd,
                nativeSessionKey: session.nativeSessionKey ?? existing?.nativeSessionKey,
                lastActivityAt: activityDate,
                lastMessagePreview: preview
            )
            cachedSessionMetadata[session.id] = summary
            return summary
        }
        let main = chats[target.mainSessionID]
        let snapshot = WorkspaceShellSnapshot(
            sessions: cachedSessions,
            lastModelName: main?.modelName,
            lastConfigOptions: main?.configOptions ?? [],
            localSender: localSender,
            updatedAt: lastSyncedAt ?? .now
        )
        snapshotCache.saveShell(snapshot)
    }

    private func detachForRecycle() -> ACPClient? {
        for entry in openings.values { entry.task.cancel() }
        openings.removeAll()
        catalogRefresh?.task.cancel()
        catalogRefresh = nil
        refreshingList = false
        for entry in observedReconciliations.values { entry.task.cancel() }
        observedReconciliations.removeAll()
        for entry in liveReconciliations.values { entry.task.cancel() }
        liveReconciliations.removeAll()
        observer?.cancel()
        let stale = client
        clearConnection(expired: false, suppressError: true)
        return stale
    }

    private func recycleConnection() {
        if let stale = detachForRecycle() {
            Task { await stale.close() }
        }
    }

    private func recycleConnectionAndClose() async {
        if let stale = detachForRecycle() {
            await stale.close()
        }
    }

    private func scheduleAutoReconnect() {
        guard makeClient != nil, sceneActive, reconnectTask == nil else { return }
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        connectionPhase = .reconnecting(attempt: attempt)
        let delay = reconnectDelay(attempt)
        reconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.sceneActive else { return }
            self.reconnectTask = nil
            await self.warmUp()
        }
    }

    private func connectIfNeeded() -> ACPClient? {
        expireIdleConnection()
        guard let connection = client ?? catalogRefresh?.client ?? makeClient?() else { return nil }
        client = connection
        coordinatedConnectPending = false
        if !connectionPhase.isConnected && !connectionPhase.isConnectingOrReconnecting {
            connectionPhase = .connecting
        }
        observe(connection)
        return connection
    }

    private func beginOpening(_ sessionID: String) -> Task<Void, Never>? {
        guard !Task.isCancelled else { return nil }
        if let entry = openings[sessionID] { return entry.task }
        expireIdleConnection()
        guard chats[sessionID]?.loaded != true else { return nil }
        let token = takeTaskToken()
        let opening = Task {
            defer {
                if openings[sessionID]?.token == token {
                    openings[sessionID] = nil
                }
            }
            await load(sessionID)
        }
        openings[sessionID] = (token, opening)
        return opening
    }

    private func load(_ sessionID: String, allowFastResume: Bool = true) async {
        guard !Task.isCancelled else { return }
        expireIdleConnection()
        guard chats[sessionID]?.loaded != true, chats[sessionID]?.loading != true else { return }
        guard let client = connectIfNeeded() else { return }
        chats[sessionID, default: ChatState()].loading = true
        chats[sessionID]?.error = nil
        observedReconciliations.removeValue(forKey: sessionID)?.task.cancel()
        liveReconciliations.removeValue(forKey: sessionID)?.task.cancel()
        liveEventsDuringLoad[sessionID] = []
        defer {
            if self.client === client {
                chats[sessionID]?.loading = false
                liveEventsDuringLoad.removeValue(forKey: sessionID)
            }
        }
        let cached = await readCachedHistoryAsync(sessionID)
        guard !Task.isCancelled, self.client === client else { return }
        await hydrateCachedTranscriptAsync(
            for: sessionID,
            preloadedHistory: cached,
            preloadedHistoryDate: cachedHistoryModifiedAt[sessionID]
        )
        guard !Task.isCancelled, self.client === client else { return }
        let cwd = sessions.first { $0.id == sessionID }?.cwd ?? target.cwd
        let fastResume = allowFastResume && historyCache != nil
        let needsImmediateFullReply = chats[sessionID]?.notificationReply.map { !$0.complete } ?? false
        // Delay the provisional recent-history fetch briefly so fast daemon-cached resumes
        // (<100ms) never emit a redundant `_riptide/session/recent` RPC. When opened from a
        // notification with only a truncated preview, fetch immediately so the daemon's <1ms
        // SQLite recent-history fast path swaps in the full reply in the first RTT.
        let preview = fastResume ? Task { [weak self] in
            if !needsImmediateFullReply {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.client === client, chats[sessionID]?.loading == true else { return }
            guard let events = try? await client.recentHistory(sessionID: sessionID, cwd: cwd),
                  !Task.isCancelled, self.client === client, chats[sessionID]?.loading == true else { return }
            showRecentHistory(events, in: sessionID)
        } : nil
        defer { preview?.cancel() }
        let canReuseHydratedTranscript =
            cached != nil
            && hydratedHistoryCheckpoints[sessionID] == cached?.checkpoint
            && hydratedHistoryUpdateCounts[sessionID] == cached?.updates.count
            && chats[sessionID]?.provisionalTranscript != nil
        do {
            let opened = try await client.load(
                sessionID: sessionID,
                cwd: cwd,
                cachedHistory: cached,
                fastResume: fastResume,
                skipEventDecodingWhenUnchanged: canReuseHydratedTranscript
            )
            guard self.client === client else { return }
            let snapshotSavedAt: Date
            if let snapshot = opened.historySnapshot {
                cachedHistorySnapshots[sessionID] = snapshot
                if snapshot.checkpoint != cached?.checkpoint {
                    let writtenAt = Date.now
                    historyCache?.write(snapshot, chat: sessionID, writtenAt: writtenAt)
                    cachedHistoryModifiedAt[sessionID] = writtenAt
                    snapshotSavedAt = writtenAt
                } else {
                    snapshotSavedAt = cachedHistoryModifiedAt[sessionID] ?? .now
                }
            } else {
                snapshotSavedAt = .now
            }
            markLoaded(opened, snapshotSavedAt: snapshotSavedAt)
        } catch ACPError.historyIncomplete where !Task.isCancelled {
            guard self.client === client || self.client == nil else { return }
            preview?.cancel()
            evictCachedHistory(for: sessionID)
            if makeClient != nil {
                if self.client === client {
                    observer?.cancel()
                    clearConnection(expired: false, suppressError: true)
                }
                Task { await client.close() }
                // Retry cleanly without any stale cache; if a cache-free fast resume also
                // failed integrity checks, fall back to standard `session/load`.
                await load(sessionID, allowFastResume: allowFastResume && cached != nil)
            } else if allowFastResume {
                chats[sessionID]?.loading = false
                liveEventsDuringLoad.removeValue(forKey: sessionID)
                await load(sessionID, allowFastResume: false)
            } else if self.client === client {
                chats[sessionID]?.error = ACPError.historyIncomplete.localizedDescription
                if !chats.values.contains(where: \.loaded) {
                    connectionPhase = .offline(ACPError.historyIncomplete.localizedDescription)
                }
            }
        } catch ACPError.fastResumeDisconnected where makeClient != nil && !Task.isCancelled {
            guard self.client === client || self.client == nil else { return }
            preview?.cancel()
            if self.client === client {
                observer?.cancel()
                clearConnection(expired: false, suppressError: true)
            }
            Task { await client.close() }
            await load(sessionID, allowFastResume: false)
        } catch {
            guard self.client === client else { return }
            if !Task.isCancelled {
                chats[sessionID]?.error = error.localizedDescription
                if !chats.values.contains(where: \.loaded) {
                    connectionPhase = .offline(error.localizedDescription)
                }
            }
            if makeClient != nil, !chats.values.contains(where: \.loaded),
               !chats.contains(where: { $0.key != sessionID && $0.value.loading }) {
                await client.close()
            }
        }
    }

    private func showCachedHistory(_ cached: ChatHistorySnapshot, in sessionID: String) {
        var transcript = Transcript()
        for event in ACPClient.historyEvents(cached.updates, sessionID: sessionID) { transcript.apply(event) }
        guard !transcript.entries.isEmpty else { return }
        transcript.restorePhotos(from: photoStore, in: sessionID)
        hydratedHistoryCheckpoints[sessionID] = cached.checkpoint
        hydratedHistoryUpdateCounts[sessionID] = cached.updates.count
        chats[sessionID, default: ChatState()].provisionalTranscript = transcript
        recordActivityDate(sessionID)
    }

    private func showRecentHistory(_ events: [ACPEvent], in sessionID: String) {
        guard !events.isEmpty, var chat = chats[sessionID] else { return }
        var recent = Transcript()
        for event in events { recent.apply(event) }
        var transcript = chat.availableHistory
        let countBefore = transcript.entries.count
        transcript.appendRecent(recent, in: sessionID)
        let adoptedPreview: Bool
        if let preview = chat.notificationReply,
           transcript.adoptReplyPreview(preview.entry, complete: preview.complete, keepFullText: true) {
            chat.notificationReply = nil
            adoptedPreview = true
        } else {
            adoptedPreview = false
        }
        guard transcript.entries.count != countBefore || adoptedPreview else { return }
        transcript.restorePhotos(from: photoStore, in: sessionID)
        hydratedHistoryCheckpoints.removeValue(forKey: sessionID)
        hydratedHistoryUpdateCounts.removeValue(forKey: sessionID)
        chat.provisionalTranscript = transcript
        chats[sessionID] = chat
    }

    public func refreshSessions(maximumPages: Int? = nil) async {
        guard !Task.isCancelled else { return }
        if let refresh = catalogRefresh {
            await refresh.task.value
            if maximumPages == nil, refresh.maximumPages != nil { await refreshSessions() }
            return
        }
        guard let lookup = client ?? makeClient?() else { listError = selected.error; return }
        refreshingList = true
        let token = takeTaskToken()
        let task = Task {
            defer {
                if catalogRefresh?.token == token {
                    catalogRefresh = nil
                    refreshingList = false
                }
            }
            let listed = await readSessions(using: lookup, maximumPages: maximumPages)
            if client !== lookup {
                await lookup.close()
            } else if !listed, makeClient != nil, !creatingChat, !chats.values.contains(where: { $0.loaded || $0.loading }) {
                observer?.cancel()
                clearConnection()
                await lookup.close()
            }
        }
        catalogRefresh = (token, maximumPages, lookup, task)
        await task.value
    }

    private func readSessions(using lookup: ACPClient, maximumPages: Int?) async -> Bool {
        listError = nil
        do {
            guard try await lookup.supportsSessionListing() else {
                let local = sessions.filter { unlistedNewChats.contains($0.id) }
                let indexed = Set(local.map(\.id))
                sessions = local + recentSideChats().compactMap { chat in
                    guard chat.id != target.mainSessionID, !indexed.contains(chat.id) else { return nil }
                    return SessionSummary(id: chat.id, title: chat.title, cwd: target.cwd)
                }
                lastSyncedAt = .now
                if self.client === lookup, !connectionPhase.isConnected { connectionPhase = .connected }
                persistShellSnapshot()
                return true
            }
            let listed = try await lookup.sessions(maximumPages: maximumPages)
            let scoped = makeClient == nil ? listed : listed.filter { $0.cwd == target.cwd }
            let indexed = Set(scoped.map(\.id))
            unlistedNewChats.subtract(indexed)
            // Some connectors only list a new chat once it has a message.
            sessions = scoped + sessions.filter {
                !indexed.contains($0.id) && (maximumPages != nil || unlistedNewChats.contains($0.id))
            }
            lastSyncedAt = .now
            if self.client === lookup, !connectionPhase.isConnected { connectionPhase = .connected }
            persistShellSnapshot()
            return true
        } catch {
            if !Task.isCancelled { listError = error.localizedDescription }
            return false
        }
    }

    public func refreshTalkHistory(in sessionID: String) async {
        guard let chat = chats[sessionID], let client, chat.loaded, !chat.loading, !chat.working,
              !chat.configuring, chat.permissions.isEmpty else { return }
        chats[sessionID]?.loading = true
        liveEventsDuringLoad[sessionID] = []
        defer {
            if self.client === client {
                chats[sessionID]?.loading = false
                liveEventsDuringLoad.removeValue(forKey: sessionID)
            }
        }
        do {
            let cwd = sessions.first { $0.id == sessionID }?.cwd ?? target.cwd
            let opened = try await client.load(sessionID: sessionID, cwd: cwd)
            guard self.client === client else { return }
            markLoaded(opened)
        } catch {
            if !Task.isCancelled, self.client === client {
                chats[sessionID]?.notice = "Voice ended, but chat history couldn’t refresh."
            }
        }
    }

    @discardableResult
    public func createChat(openClaw: Bool = false) async -> Bool {
        let previous = selectedID
        guard let id = await createSideChat(openClaw: openClaw), selectedID == previous else { return false }
        selectedID = id
        return true
    }

    public func createSideChat(openClaw: Bool = false) async -> String? {
        guard !creatingChat, !Task.isCancelled else { return nil }
        guard let client = connectIfNeeded() else { listError = selected.error; return nil }
        creatingChat = true
        listError = nil
        defer { creatingChat = false }
        do {
            let selectedBeforeCreation = selectedID
            let nativeKey: String?
            if openClaw {
                let currentKey = try await openClawSessionKey(for: selectedBeforeCreation, using: client)
                let parts = currentKey.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, !parts[1].isEmpty,
                      parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else {
                    throw ACPError.rejected("OpenClaw didn’t report a valid agent for this chat.")
                }
                nativeKey = "agent:\(parts[1]):riptide-\(UUID().uuidString.lowercased())"
            } else {
                nativeKey = nil
            }
            guard self.client === client, selectedID == selectedBeforeCreation else { return nil }
            let opened = try await client.newSession(cwd: target.cwd, nativeSessionKey: nativeKey)
            guard self.client === client else { throw ACPError.disconnected }
            let sessionID = opened.id
            markLoaded(opened)
            newlyCreatedOpenClawKeys[sessionID] = opened.nativeSessionKey
            unlistedNewChats.insert(sessionID)
            sessions.removeAll { $0.id == sessionID }
            sessions.insert(SessionSummary(id: sessionID, title: "Untitled chat", cwd: target.cwd,
                                           nativeSessionKey: opened.nativeSessionKey), at: 0)
            persistShellSnapshot()
            return sessionID
        } catch {
            listError = error.localizedDescription
            return nil
        }
    }

    public func setConfigOption(_ configID: String, value: String, sessionID: String) async {
        guard let client, sessionID == selectedID, let chat = chats[sessionID],
              chat.loaded, !chat.loading, !chat.working, !chat.configuring,
              let option = chat.configOptions.first(where: { $0.id == configID && $0.currentValue != value
                  && $0.choices.contains(where: { $0.id == value }) }) else { return }
        chats[sessionID]?.configError = nil
        chats[sessionID]?.configuring = true
        defer { chats[sessionID]?.configuring = false }
        do {
            let options = try await client.setConfigOption(sessionID: sessionID, configID: configID, value: value,
                                                          isBoolean: option.isBoolean)
            guard self.client === client, let current = chats[sessionID] else { return }
            // A usage notification can be applied before the configuration reply reaches this task.
            chats[sessionID]?.setConfiguration(options, preservingContext: current.contextRevision != chat.contextRevision)
            if sessionID == target.mainSessionID { persistShellSnapshot() }
        } catch {
            chats[sessionID]?.configError = error.localizedDescription
        }
    }

    @discardableResult
    public func submit(_ rawText: String, attachments: [ChatAttachment] = [],
                       onSent: (@MainActor () -> Void)? = nil,
                       onWritten: (@MainActor @Sendable () -> Void)? = nil,
                       onRejected: (@MainActor @Sendable () -> Void)? = nil,
                       beforePrompt: (@MainActor () async -> Void)? = nil) -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return startPrompt(text, attachments: attachments, in: selectedID, onSent: onSent,
                           onWritten: onWritten, onRejected: onRejected, beforePrompt: beforePrompt)
    }

    @discardableResult
    private func startPrompt(_ rawText: String, attachments: [ChatAttachment] = [], in sessionID: String,
                             onSent: (@MainActor () -> Void)? = nil,
                             onWritten: (@MainActor @Sendable () -> Void)? = nil,
                             onRejected: (@MainActor @Sendable () -> Void)? = nil,
                             beforePrompt: (@MainActor () async -> Void)? = nil) -> Bool {
        let text = AssistantCitation.expandForProvider(rawText)
        let message = SentPhotoMessage(text: text, attachments: attachments)
        guard let client = preparePrompt(message.text, photos: message.photos, for: sessionID) else { return false }
        observedReconciliations.removeValue(forKey: sessionID)?.task.cancel()
        let entryID = chats[sessionID]?.transcript.activePromptID
        let photoID = message.photos.isEmpty ? nil : entryID
        attachmentDeliveries[sessionID] = onSent
        chats[sessionID]?.preparingPrompt = beforePrompt != nil
        chats[sessionID]?.sendingAttachmentDraft = onWritten != nil
        liveReconciliations.removeValue(forKey: sessionID)?.task.cancel()
        reconciledOrphanedPrompts.remove(sessionID)
        prompts[sessionID] = Task {
            var completed = false
            var settled = false
            defer { finishPrompt(sessionID, from: client, advanceQueue: completed, promptSettled: settled) }
            await beforePrompt?()
            guard self.client === client else { return }
            chats[sessionID]?.preparingPrompt = false
            if chats[sessionID]?.stopping == true {
                chats[sessionID]?.notice = "Reply stopped."
                return
            }
            do {
                if let photoID { try photoStore.save(message, id: photoID.uuidString, chat: sessionID) }
                let completion = try await client.promptWithDelivery(text, sessionID: sessionID, attachments: attachments,
                                                                     photoID: photoID) {
                    await self.promptWritten(in: sessionID, entryID: entryID, onWritten: onWritten)
                }
                guard self.client === client else { return }
                settled = true
                let reason = completion.reason
                if reason != "cancelled" {
                    promptWritten(in: sessionID, entryID: entryID, onWritten: onWritten)
                    attachmentDeliveries.removeValue(forKey: sessionID)?()
                }
                chats[sessionID]?.transcript.acknowledgePrompt()
                if completion.timedOut {
                    chats[sessionID]?.replyTimedOut = true
                    return
                }
                switch reason {
                case "end_turn":
                    completed = true
                    chats[sessionID]?.transcript.markPromptSeen()
                    if let reply = chats[sessionID]?.transcript.latestAssistantText,
                       let preview = WorkspaceAttention.preview(reply) {
                        completedReplies[sessionID] = CompletedReply(date: .now, preview: preview)
                    }
                    lastSyncedAt = .now
                    persistTranscriptSnapshot(for: sessionID)
                    persistShellSnapshot()
                case "cancelled": chats[sessionID]?.notice = "Reply stopped."
                case "max_tokens": chats[sessionID]?.notice = "The agent reached its reply limit."
                default: chats[sessionID]?.notice = "The agent ended this turn early."
                }
            } catch {
                guard self.client === client else { return }
                if reconciledOrphanedPrompts.contains(sessionID) { return }
                if let error = error as? ACPError,
                   chats[sessionID]?.transcript.entries.first(where: { $0.id == entryID })?.receipt == nil {
                    switch error {
                    case .rejected, .invalidParameters, .methodUnavailable:
                        onRejected?()
                        if let photoID { photoStore.remove(id: photoID.uuidString, chat: sessionID) }
                    default: break
                    }
                }
                chats[sessionID]?.error = error.localizedDescription
            }
        }
        return true
    }

    private func promptWritten(in sessionID: String, entryID: UUID?,
                               onWritten: (@MainActor @Sendable () -> Void)?) {
        guard let onWritten, let entryID, let chat = chats[sessionID], chat.submittingPrompt,
              chat.sendingAttachmentDraft, chat.transcript.activePromptID == entryID else { return }
        chats[sessionID]?.sendingAttachmentDraft = false
        onWritten()
    }

    public func reportSteeringUnavailable(_ message: String, in sessionID: String) {
        chats[sessionID]?.steeringError = message
    }

    public func steer(_ rawText: String, attachments: [ChatAttachment] = [], in sessionID: String,
                      allowQueueFallback: Bool? = nil) async -> Bool {
        let allowQueue = allowQueueFallback ?? !alwaysSteer
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = AssistantCitation.expandForProvider(trimmed)
        guard let client, let chat = chats[sessionID], sessionID == selectedID,
              !text.isEmpty || !attachments.isEmpty,
              chat.loaded, !chat.loading, !chat.configuring, !chat.stopping, !chat.steering else { return false }
        if !chat.working { return startPrompt(text, attachments: attachments, in: sessionID) }
        guard chat.canSteer else {
            chats[sessionID]?.steeringError = allowQueue
                ? "This reply can’t be steered. Use Queue to send your follow-up."
                : "This reply can’t be steered right now."
            return false
        }
        guard chat.canSteer(attachments: attachments) else {
            chats[sessionID]?.steeringError = allowQueue
                ? "This host can’t steer image attachments while a reply is running. Hold Send to queue the message instead."
                : "This host can’t steer image attachments while a reply is running."
            return false
        }
        if chat.preparingPrompt {
            chats[sessionID]?.steeringError = "This reply is still starting. Try again in a moment."
            return false
        }
        let prompt = prompts[sessionID]
        let observedAdmissionID = chat.submittingPrompt ? nil : chat.steerAdmissionID
        let message = SentPhotoMessage(text: text, attachments: attachments)
        let photoID = message.photos.isEmpty ? nil : UUID()
        chats[sessionID]?.steering = true
        chats[sessionID]?.steeringError = nil
        defer {
            if self.client === client {
                chats[sessionID]?.steering = false
                drainQueue(in: sessionID)
            }
        }
        do {
            if let photoID { try photoStore.save(message, id: photoID.uuidString, chat: sessionID) }
            let outcome = try await client.steerOutcome(text, sessionID: sessionID, attachments: attachments,
                                                        photoID: photoID, observedAdmissionID: observedAdmissionID,
                                                        allowQueueHint: allowQueue)
            guard self.client === client else {
                if let photoID { photoStore.remove(id: photoID.uuidString, chat: sessionID) }
                return false
            }
            if outcome == .accepted {
                chats[sessionID]?.transcript.addSteering(message.text, photos: message.photos, sender: localSender)
                loadedHistoryCheckpoints.removeValue(forKey: sessionID)
                loadedHistoryUpdateCounts.removeValue(forKey: sessionID)
                return true
            }
            if let photoID { photoStore.remove(id: photoID.uuidString, chat: sessionID) }
            if outcome == .notDelivered {
                if startPrompt(text, attachments: attachments, in: sessionID) { return true }
                if allowQueue {
                    var followUp = QueuedChatMessage(text: text, attachments: attachments)
                    followUp.confirmedUndelivered = true
                    chats[sessionID]?.queuedMessages.append(followUp)
                    recordQueuedState(sessionID)
                    return true
                }
                await prompt?.value
                guard self.client === client, !Task.isCancelled else { return false }
                if startPrompt(text, attachments: attachments, in: sessionID) { return true }
                chats[sessionID]?.steeringError = "That reply ended before it could be steered. Your draft is still here."
                return false
            }
            await prompt?.value
            guard self.client === client, !Task.isCancelled else { return false }
            if observedAdmissionID != nil, chats[sessionID]?.working == true {
                chats[sessionID]?.steeringError = "That reply ended before it could be steered. Your draft is still here."
                return false
            }
            return startPrompt(text, attachments: attachments, in: sessionID)
        } catch {
            if let photoID { photoStore.remove(id: photoID.uuidString, chat: sessionID) }
            if self.client === client {
                if !message.text.isEmpty { chats[sessionID]?.uncertainFollowUp = message.text }
                chats[sessionID]?.steeringError = error.localizedDescription
            }
            return false
        }
    }

    public func continueAfterTimeout(in sessionID: String) -> Bool {
        guard let chat = chats[sessionID], chat.replyTimedOut, !chat.steering else { return false }
        var prompt = "Continue the previous request. First verify what already happened and only perform the remaining work."
        if let followUp = chat.uncertainFollowUp {
            prompt += "\n\nMy follow-up was:\n\(followUp)"
        }
        return startPrompt(prompt, in: sessionID)
    }

    public func enqueue(_ rawText: String, attachments: [ChatAttachment] = [], in sessionID: String) -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let waitingForConnection = canQueueWhileConnecting(in: sessionID)
        guard chats[sessionID]?.loaded == true || waitingForConnection,
              !text.isEmpty || !attachments.isEmpty else { return false }
        var message = QueuedChatMessage(text: text, attachments: attachments)
        message.waitingForConnection = waitingForConnection
        chats[sessionID, default: ChatState()].queuedMessages.append(message)
        recordQueuedState(sessionID)
        chats[sessionID]?.steeringError = nil
        if waitingForConnection, chats[sessionID]?.loading != true, openings[sessionID] == nil {
            reconnectTask?.cancel()
            reconnectTask = nil
            Task { await self.open(sessionID) }
        } else {
            drainQueue(in: sessionID)
        }
        return true
    }

    public func canQueueWhileConnecting(in sessionID: String) -> Bool {
        makeClient != nil && sessionID == selectedID && chats[sessionID]?.loaded != true
    }

    public func removeQueuedMessage(_ id: UUID, in sessionID: String) {
        guard chats[sessionID]?.sendingQueuedID != id else { return }
        chats[sessionID]?.queuedMessages.removeAll { $0.id == id }
        if chats[sessionID]?.queuedMessages.isEmpty == true { chats[sessionID]?.queuePaused = false }
        recordQueuedState(sessionID)
    }

    public func resumeQueue(in sessionID: String) {
        chats[sessionID]?.queuePaused = false
        drainQueue(in: sessionID)
    }

    /// Dispatches a specific queued message immediately:
    /// - When the turn is active, steers with `allowQueueFallback: false` and restores the message
    ///   at its original queue index if steering is not delivered or fails.
    /// - When the turn is idle or the queue is paused, starts a prompt for the tapped message
    ///   specifically instead of draining from the queue head.
    public func sendQueuedMessageNow(_ id: UUID, in sessionID: String) async -> Bool {
        guard let chat = chats[sessionID],
              let originalIndex = chat.queuedMessages.firstIndex(where: { $0.id == id }),
              chat.sendingQueuedID == nil else { return false }
        let message = chat.queuedMessages[originalIndex]

        if !chat.working {
            chats[sessionID]?.queuedMessages.remove(at: originalIndex)
            if chats[sessionID]?.queuedMessages.isEmpty == true {
                chats[sessionID]?.queuePaused = false
            }
            recordQueuedState(sessionID)
            let started: Bool
            if message.attachments.isEmpty {
                started = startPrompt(message.text, in: sessionID)
            } else {
                started = startPrompt(message.text, attachments: message.attachments, in: sessionID)
            }
            if !started {
                var restored = chats[sessionID]?.queuedMessages ?? []
                if !restored.contains(where: { $0.id == message.id }) {
                    restored.insert(message, at: min(originalIndex, restored.count))
                    chats[sessionID]?.queuedMessages = restored
                    recordQueuedState(sessionID)
                }
            }
            return started
        }

        guard chat.canSteer(attachments: message.attachments) else { return false }
        let activeClient = client
        chats[sessionID]?.queuedMessages.remove(at: originalIndex)
        recordQueuedState(sessionID)
        chats[sessionID]?.sendingQueuedID = message.id
        let sent = await steer(
            message.text,
            attachments: message.attachments,
            in: sessionID,
            allowQueueFallback: false
        )
        guard self.client === activeClient else { return false }
        if chats[sessionID]?.sendingQueuedID == message.id {
            chats[sessionID]?.sendingQueuedID = nil
        }
        if !sent {
            var restored = chats[sessionID]?.queuedMessages ?? []
            if !restored.contains(where: { $0.id == message.id }) {
                restored.insert(message, at: min(originalIndex, restored.count))
                chats[sessionID]?.queuedMessages = restored
                recordQueuedState(sessionID)
            }
        } else if chats[sessionID]?.queuedMessages.isEmpty == true {
            chats[sessionID]?.queuePaused = false
        }
        return sent
    }

    private func drainQueue(in sessionID: String) {
        guard let chat = chats[sessionID], !chat.steering, chat.sendingQueuedID == nil,
              let index = chat.queuedMessages.firstIndex(where: { !chat.queuePaused || $0.confirmedUndelivered }) else { return }
        let message = chat.queuedMessages[index]
        if alwaysSteer, message.waitingForConnection,
           chat.loaded, chat.working, chat.canSteer(attachments: message.attachments), sessionID == selectedID {
            let activeClient = client
            chats[sessionID]?.queuedMessages[index].waitingForConnection = false
            chats[sessionID]?.sendingQueuedID = message.id
            Task {
                let sent = await self.steer(message.text, attachments: message.attachments,
                                            in: sessionID, allowQueueFallback: false)
                guard self.client === activeClient else { return }
                if self.chats[sessionID]?.sendingQueuedID == message.id {
                    self.chats[sessionID]?.sendingQueuedID = nil
                }
                if sent {
                    self.removeQueuedMessage(message.id, in: sessionID)
                    self.drainQueue(in: sessionID)
                } else {
                    self.chats[sessionID]?.queuePaused = true
                }
            }
            return
        }
        if message.attachments.isEmpty && !message.waitingForConnection {
            if startPrompt(message.text, in: sessionID) { removeQueuedMessage(message.id, in: sessionID) }
            return
        }
        let delivered: @MainActor @Sendable () -> Void = { [weak self] in
            self?.chats[sessionID]?.sendingQueuedID = nil
            self?.removeQueuedMessage(message.id, in: sessionID)
        }
        if startPrompt(message.text, attachments: message.attachments, in: sessionID,
                       onSent: message.attachments.isEmpty ? nil : delivered,
                       onWritten: message.attachments.isEmpty ? delivered : nil) {
            // A reconnect can only replay a queued send that has not been attempted.
            chats[sessionID]?.queuedMessages[index].waitingForConnection = false
            chats[sessionID]?.sendingQueuedID = message.id
        }
    }

    public func submitHermesVoice(_ rawText: String, in sessionID: String) async throws -> String {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let client = preparePrompt(text, for: sessionID) else {
            throw ACPError.rejected("This chat is already working or no longer open.")
        }
        var completed = false
        var settled = false
        defer { finishPrompt(sessionID, from: client, advanceQueue: completed, promptSettled: settled) }
        do {
            let reply = try await client.promptForVoice(text, sessionID: sessionID)
            settled = true
            chats[sessionID]?.transcript.acknowledgePrompt()
            completed = !reply.isEmpty
            return reply
        } catch {
            if !Task.isCancelled { chats[sessionID]?.error = error.localizedDescription }
            throw error
        }
    }

    public func openClawVoiceSessionKey(for sessionID: String) async throws -> String {
        guard let client, selectedID == sessionID, selected.loaded else { throw ACPError.disconnected }
        let key = try await openClawSessionKey(for: sessionID, using: client)
        guard selectedID == sessionID, selected.loaded else { throw ACPError.disconnected }
        return key
    }

    private func openClawSessionKey(for sessionID: String, using client: ACPClient) async throws -> String {
        if let bound = newlyCreatedOpenClawKeys[sessionID] { return bound }
        let refreshed = try await client.sessions()
        guard self.client === client,
              let listed = refreshed.first(where: { $0.id == sessionID && $0.cwd == target.cwd }),
              let key = listed.nativeSessionKey ?? (listed.id.hasPrefix("agent:") ? listed.id : nil),
              key.hasPrefix("agent:") else {
            throw ACPError.rejected("The ACP host didn’t report this chat’s OpenClaw session key.")
        }
        return key
    }

    private func preparePrompt(_ text: String, photos: [TranscriptPhoto] = [], for sessionID: String) -> ACPClient? {
        guard let client, let chat = chats[sessionID], !text.isEmpty || !photos.isEmpty, chat.loaded, !chat.loading,
              !chat.working, !chat.configuring else { return nil }
        if let index = sessions.firstIndex(where: { $0.id == sessionID && $0.title == "Untitled chat" }) {
            let row = sessions[index]
            sessions[index] = SessionSummary(id: sessionID, title: String((text.isEmpty ? photos.first?.name ?? text : text).prefix(48)), cwd: row.cwd,
                                             nativeSessionKey: row.nativeSessionKey)
        }
        observe(client)
        chats[sessionID]?.transcript.addPrompt(text, photos: photos, sender: localSender)
        loadedHistoryCheckpoints.removeValue(forKey: sessionID)
        recordActivityDate(sessionID)
        let turnStart = Date.now
        chats[sessionID]?.submittingPrompt = true
        chats[sessionID]?.turnStartedAt = turnStart
        chats[sessionID]?.preservedTurnStartedAt = turnStart
        chats[sessionID]?.preservedSteerAdmissionID = nil
        chats[sessionID]?.turnStartIsAuthoritative = false
        recordWorkingState(sessionID)
        chats[sessionID]?.plan = []
        chats[sessionID]?.error = nil
        chats[sessionID]?.steeringError = nil
        chats[sessionID]?.notice = nil
        chats[sessionID]?.replyTimedOut = false
        chats[sessionID]?.uncertainFollowUp = nil
        return client
    }

    private func finishPrompt(_ sessionID: String, from client: ACPClient, advanceQueue: Bool,
                              promptSettled: Bool = false) {
        guard self.client === client else { return }
        flushPendingDelta()
        if reconciledOrphanedPrompts.remove(sessionID) != nil {
            prompts[sessionID] = nil
            attachmentDeliveries.removeValue(forKey: sessionID)
            return
        }
        prompts[sessionID] = nil
        attachmentDeliveries.removeValue(forKey: sessionID)
        guard var chat = chats[sessionID] else { return }
        chat.sendingQueuedID = nil
        chat.submittingPrompt = false
        chat.sendingAttachmentDraft = false
        chat.stopping = false
        if promptSettled {
            // A settled `session/prompt` response is authoritative even if a trailing
            // `turnWorking: false` notification was reordered, omitted, or dropped.
            chat.agentWorking = false
            chat.steerAdmissionID = nil
        }
        if !chat.working {
            chat.turnStartedAt = nil
            chat.preservedTurnStartedAt = nil
            chat.preservedSteerAdmissionID = nil
            chat.turnStartIsAuthoritative = false
            chat.transcript.finishPrompt()
        }
        if !advanceQueue, !chat.queuedMessages.isEmpty { chat.queuePaused = true }
        chats[sessionID] = chat
        recordWorkingState(sessionID)
        drainQueue(in: sessionID)
    }

    public func stop() async {
        let sessionID = selectedID
        guard let client, selected.canStop, !selected.stopping else { return }
        chats[sessionID]?.stopping = true
        do { try await client.cancel(sessionID: sessionID) }
        catch {
            chats[sessionID]?.error = error.localizedDescription
            chats[sessionID]?.stopping = false
        }
    }

    public func answer(_ request: PermissionRequest, optionID: String?) async {
        guard selectedID == request.sessionID, let client else { return }
        do { try await client.resolve(request.id, optionID: optionID) }
        catch { chats[request.sessionID]?.error = error.localizedDescription }
    }

    public func answerPairing(_ request: PermissionRequest, connectedName: String?) async {
        guard let client, let invitation = HermesPairingInvitation(request),
              chats[request.sessionID]?.permissions.contains(request) == true else { return }
        chats[request.sessionID]?.transcript.addPairingReceipt(name: connectedName ?? invitation.displayName,
                                                              connected: connectedName != nil)
        loadedHistoryCheckpoints.removeValue(forKey: request.sessionID)
        do {
            try await client.resolve(request.id, optionID: connectedName == nil ? "skip" : invitation.optionID)
        } catch {
            chats[request.sessionID]?.error = error.localizedDescription
        }
    }

    public func readPurchaseMandate(_ mandateID: String) async throws -> PurchaseMandate {
        guard let client else { throw PurchaseApprovalError.unavailable }
        return try await client.readPurchaseMandate(mandateID)
    }

    public func approvePurchase(
        _ request: PermissionRequest,
        mandate: PurchaseMandate,
        signatureBase64: String,
        publicKeyBase64: String,
        deviceID: String,
        authMethod: String
    ) async throws -> PurchaseApprovalDecisionResult {
        guard let client, let invitation = PurchaseApprovalInvitation(request),
              chats[request.sessionID]?.permissions.contains(request) == true else {
            throw PurchaseApprovalError.unavailable
        }
        let result = try await client.decidePurchaseMandate(
            invitation.mandateID,
            approve: true,
            mandateSHA256: mandate.mandateSHA256,
            signatureBase64: signatureBase64,
            publicKeyBase64: publicKeyBase64,
            deviceID: deviceID,
            authMethod: authMethod
        )
        guard result.status == "approved" else {
            throw PurchaseApprovalError.rejected("Host returned status '\(result.status)' instead of approved.")
        }
        try await client.resolve(request.id, optionID: invitation.optionID)
        return result
    }

    public func declinePurchase(_ request: PermissionRequest, note: String = "Declined from Riptide") async {
        guard let client, let invitation = PurchaseApprovalInvitation(request),
              chats[request.sessionID]?.permissions.contains(request) == true else { return }
        _ = try? await client.decidePurchaseMandate(invitation.mandateID, approve: false, note: note)
        do {
            try await client.resolve(request.id, optionID: "skip")
        } catch {
            chats[request.sessionID]?.error = error.localizedDescription
        }
    }

    public func approveInlinePurchase(
        mandate: PurchaseMandate,
        signatureBase64: String,
        publicKeyBase64: String,
        deviceID: String,
        authMethod: String
    ) async throws -> PurchaseApprovalDecisionResult {
        guard let client else {
            throw PurchaseApprovalError.unavailable
        }
        let result = try await client.decidePurchaseMandate(
            mandate.mandateID,
            approve: true,
            mandateSHA256: mandate.mandateSHA256,
            signatureBase64: signatureBase64,
            publicKeyBase64: publicKeyBase64,
            deviceID: deviceID,
            authMethod: authMethod
        )
        guard result.status == "approved" else {
            throw PurchaseApprovalError.rejected("Host returned status '\(result.status)' instead of approved.")
        }
        return result
    }

    public func declineInlinePurchase(
        _ mandateID: String,
        note: String = "Declined from Riptide"
    ) async throws -> PurchaseApprovalDecisionResult {
        guard let client else {
            throw PurchaseApprovalError.unavailable
        }
        return try await client.decidePurchaseMandate(mandateID, approve: false, note: note)
    }

    public func readSignetOAuthStatus() async throws -> SignetOAuthStatus {
        guard let client else {
            throw SignetOAuthError.unavailable
        }
        return try await client.readSignetOAuthStatus()
    }

    public func startSignetOAuth(
        integrationID: String,
        instanceID: String = "personal",
        label: String? = nil,
        scopes: String? = nil,
        redirectURI: String = SignetOAuthStart.defaultRedirectURI,
        grantAgentID: String = "*",
        oauthClientKey: String? = nil
    ) async throws -> SignetOAuthStart {
        guard let client else {
            throw SignetOAuthError.unavailable
        }
        return try await client.startSignetOAuth(
            integrationID: integrationID,
            instanceID: instanceID,
            label: label,
            scopes: scopes,
            redirectURI: redirectURI,
            grantAgentID: grantAgentID,
            oauthClientKey: oauthClientKey
        )
    }

    public func completeSignetOAuth(
        state: String,
        code: String,
        grantAgentID: String = "*"
    ) async throws -> SignetOAuthCompletion {
        guard let client else {
            throw SignetOAuthError.unavailable
        }
        return try await client.completeSignetOAuth(
            state: state,
            code: code,
            grantAgentID: grantAgentID
        )
    }

    public func readSignetOverview() async throws -> SignetOverview {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.readSignetOverview()
    }

    public func saveSignetOAuthClient(
        integrationID: String,
        clientID: String,
        clientSecret: String = ""
    ) async throws {
        guard let client else { throw SignetOAuthError.unavailable }
        try await client.saveSignetOAuthClient(
            integrationID: integrationID,
            clientID: clientID,
            clientSecret: clientSecret
        )
    }

    public func connectSignetDirect(
        integrationID: String,
        instanceID: String = "personal",
        label: String = "",
        authType: String = "",
        token: String = "",
        url: String = "",
        grantAgentID: String = "*"
    ) async throws -> SignetOAuthCompletion {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.connectSignetDirect(
            integrationID: integrationID,
            instanceID: instanceID,
            label: label,
            authType: authType,
            token: token,
            url: url,
            grantAgentID: grantAgentID
        )
    }

    public func disconnectSignet(upstreamID: String, deleteAccount: Bool = true) async throws {
        guard let client else { throw SignetOAuthError.unavailable }
        try await client.disconnectSignet(upstreamID: upstreamID, deleteAccount: deleteAccount)
    }

    public func updateSignetAgentGrants(
        agentID: String,
        grants: [SignetAgentGrant],
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws -> SignetAgentRecord {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.updateSignetAgentGrants(
            agentID: agentID,
            grants: grants,
            ownerChallengeID: ownerChallengeID,
            ownerSignatureHex: ownerSignatureHex
        )
    }

    public func upsertSignetCronMandate(
        agentID: String,
        jobID: String,
        name: String,
        instruction: String,
        allowedTools: [String],
        maxWritesPerRun: Int = 25,
        expiresAt: Int? = nil,
        enabled: Bool = true,
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws -> SignetCronMandateRecord {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.upsertSignetCronMandate(
            agentID: agentID,
            jobID: jobID,
            name: name,
            instruction: instruction,
            allowedTools: allowedTools,
            maxWritesPerRun: maxWritesPerRun,
            expiresAt: expiresAt,
            enabled: enabled,
            ownerChallengeID: ownerChallengeID,
            ownerSignatureHex: ownerSignatureHex
        )
    }

    public func deleteSignetCronMandate(
        mandateID: String,
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws {
        guard let client else { throw SignetOAuthError.unavailable }
        try await client.deleteSignetCronMandate(
            mandateID: mandateID,
            ownerChallengeID: ownerChallengeID,
            ownerSignatureHex: ownerSignatureHex
        )
    }

    public func enrollSignetOwnerKey(
        pubkeyHex: String,
        label: String = "Riptide iPhone Face ID",
        keyType: String = "ios_secure_enclave"
    ) async throws -> SignetOwnerEnrollResult {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.enrollSignetOwnerKey(
            pubkeyHex: pubkeyHex,
            label: label,
            keyType: keyType
        )
    }

    public func readSignetOwnerKeyStatus(requestID: String) async throws -> SignetOwnerEnrollStatus {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.readSignetOwnerKeyStatus(requestID: requestID)
    }

    public func createSignetAgent(
        id: String,
        name: String,
        description: String = "",
        grants: [SignetAgentGrant] = [],
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws -> SignetCreatedAgent {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.createSignetAgent(
            id: id,
            name: name,
            description: description,
            grants: grants,
            ownerChallengeID: ownerChallengeID,
            ownerSignatureHex: ownerSignatureHex
        )
    }

    public func updateSignetJudge(provider: String, model: String, baseURL: String = "") async throws {
        guard let client else { throw SignetOAuthError.unavailable }
        try await client.updateSignetJudge(provider: provider, model: model, baseURL: baseURL)
    }

    public func testSignetJudge() async throws -> SignetJudgeTestResult {
        guard let client else { throw SignetOAuthError.unavailable }
        return try await client.testSignetJudge()
    }

    public func resolveSignetEscalation(escalationID: String, approve: Bool, note: String = "") async throws {
        guard let client else { throw SignetOAuthError.unavailable }
        try await client.resolveSignetEscalation(escalationID: escalationID, approve: approve, note: note)
    }

    private func flushPendingDelta() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard let pending = pendingDelta else { return }
        pendingDelta = nil
        lastDeltaFlush = .now
        receiveLive(.message(
            sessionID: pending.sessionID,
            messageID: pending.messageID,
            role: pending.role,
            text: pending.text,
            timestamp: pending.timestamp
        ))
    }

    private func schedulePendingDeltaFlush() {
        guard deltaFlushTask == nil else { return }
        deltaFlushTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            self?.flushPendingDelta()
        }
    }

    private func observe(_ client: ACPClient) {
        guard observer == nil else { return }
        scheduleIdleExpiration()
        observer = Task { [weak self] in
            for await event in client.events {
                guard let self, self.client === client, !Task.isCancelled else { break }
                if case .jobsChanged(let snapshot, let events) = event {
                    flushPendingDelta()
                    handleJobsChanged(snapshot, events: events)
                    continue
                }
                if liveEventsDuringLoad[event.sessionID] != nil {
                    // The stream can reach the model before the task awaiting session/load.
                    liveEventsDuringLoad[event.sessionID]?.append(event)
                } else if case .message(let sessionID, let messageID, let role, let text, let timestamp) = event {
                    if let pending = pendingDelta,
                       pending.sessionID == sessionID,
                       pending.messageID == messageID,
                       pending.role == role {
                        pendingDelta?.text.append(text)
                        if pendingDelta?.timestamp == nil { pendingDelta?.timestamp = timestamp }
                        schedulePendingDeltaFlush()
                    } else {
                        flushPendingDelta()
                        if let last = lastDeltaFlush, last.duration(to: .now) < .milliseconds(24) {
                            pendingDelta = (sessionID, messageID, role, text, timestamp)
                            schedulePendingDeltaFlush()
                        } else {
                            lastDeltaFlush = .now
                            receiveLive(event)
                        }
                    }
                } else {
                    flushPendingDelta()
                    receiveLive(event)
                }
            }
            guard let self, self.makeClient != nil, self.client === client, !Task.isCancelled else { return }
            self.flushPendingDelta()
            self.clearConnection()
            if self.sceneActive && (self.connectionInUse || self.autoReconnectActive) {
                self.scheduleAutoReconnect()
            }
        }
    }

    private func scheduleIdleExpiration() {
        idleTask?.cancel()
        idleTask = nil
        idleDeadline = nil
        guard let idleTimeout, client != nil, !connectionInUse, !voiceConnectionInUse else { return }
        let deadline = ContinuousClock.now + idleTimeout
        idleDeadline = deadline
        idleTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            self?.expireIdleConnection()
        }
    }

    private func expireIdleConnection() {
        guard let client, let idleDeadline, ContinuousClock.now >= idleDeadline else { return }
        // Active turns and unanswered approvals must keep their live connection.
        if creatingChat || catalogRefresh != nil || chats.values.contains(where: {
            $0.loading || $0.working || $0.preparingPrompt || $0.steering || $0.configuring || !$0.permissions.isEmpty
        }) {
            scheduleIdleExpiration()
            return
        }
        observer?.cancel()
        clearConnection(expired: true)
        Task { await client.close() }
    }

    private func clearConnection(expired: Bool = false, reason: String? = nil, suppressError: Bool = false) {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        pendingDelta = nil
        client = nil
        observer = nil
        if expired {
            connectionPhase = .idle
        } else if !suppressError {
            connectionPhase = .offline(reason ?? ACPError.disconnected.localizedDescription)
        }
        scheduleIdleExpiration()
        pendingApprovalSince.removeAll()
        workingChats.removeAll()
        prompts.removeAll()
        for entry in observedReconciliations.values { entry.task.cancel() }
        observedReconciliations.removeAll()
        for entry in liveReconciliations.values { entry.task.cancel() }
        liveReconciliations.removeAll()
        reconciledOrphanedPrompts.removeAll()
        attachmentDeliveries.removeAll()
        liveEventsDuringLoad.removeAll()
        let previousLoadedCheckpoints = loadedHistoryCheckpoints
        let previousLoadedUpdateCounts = loadedHistoryUpdateCounts
        loadedHistoryCheckpoints.removeAll()
        loadedHistoryUpdateCounts.removeAll()
        newlyCreatedOpenClawKeys.removeAll()
        for id in Array(chats.keys) {
            guard var chat = chats[id] else { continue }
            if chat.loaded, !chat.transcript.entries.isEmpty {
                var preserved = chat.transcript
                preserved.finishPrompt()
                preserved.closeOpenMessage()
                chat.provisionalTranscript = preserved
                if let checkpoint = previousLoadedCheckpoints[id],
                   let updateCount = previousLoadedUpdateCounts[id] {
                    hydratedHistoryCheckpoints[id] = checkpoint
                    hydratedHistoryUpdateCounts[id] = updateCount
                } else {
                    hydratedHistoryCheckpoints.removeValue(forKey: id)
                    hydratedHistoryUpdateCounts.removeValue(forKey: id)
                }
            } else if !chat.transcript.entries.isEmpty, chat.provisionalTranscript == nil {
                var preserved = chat.transcript
                preserved.finishPrompt()
                preserved.closeOpenMessage()
                chat.provisionalTranscript = preserved
                hydratedHistoryCheckpoints.removeValue(forKey: id)
                hydratedHistoryUpdateCounts.removeValue(forKey: id)
            } else if chat.provisionalTranscript == nil {
                hydratedHistoryCheckpoints.removeValue(forKey: id)
                hydratedHistoryUpdateCounts.removeValue(forKey: id)
            }
            if chat.loaded {
                chat.connectionLost = true
                if !expired && !suppressError && !chat.hasDisplayHistory {
                    chat.error = reason ?? ACPError.disconnected.localizedDescription
                }
            } else if chat.loading && !suppressError && chat.error == nil {
                chat.error = reason ?? ACPError.disconnected.localizedDescription
            }
            chat.queuePaused = !chat.queuedMessages.isEmpty &&
                (chat.queuePaused || chat.working || chat.queuedMessages.contains { !$0.waitingForConnection })
            chat.transcript.finishPrompt()
            chat.context = nil
            chat.loading = false
            chat.loaded = false
            if chat.working, let startedAt = chat.turnStartedAt ?? chat.preservedTurnStartedAt {
                chat.preservedTurnStartedAt = startedAt
                chat.preservedSteerAdmissionID = chat.steerAdmissionID ?? chat.preservedSteerAdmissionID
            } else if !chat.connectionLost {
                chat.preservedTurnStartedAt = nil
                chat.preservedSteerAdmissionID = nil
            }
            chat.turnStartIsAuthoritative = false
            chat.submittingPrompt = false
            chat.sendingAttachmentDraft = false
            chat.agentWorking = false
            chat.turnStartedAt = nil
            chat.steerAdmissionID = nil
            chat.stopping = false
            chat.preparingPrompt = false
            chat.steering = false
            chat.sendingQueuedID = nil
            chat.permissions = []
            chats[id] = chat
        }
    }

    public func readGeneratedImage(_ imageID: UUID, in sessionID: String) async throws -> Data {
        guard let client, chats[sessionID]?.loaded == true else { throw ACPError.disconnected }
        return try await client.readGeneratedImage(imageID, sessionID: sessionID)
    }

    public func readDemoMedia(_ assetID: UUID) async throws -> DemoAssetPayload {
        guard let client else { throw ACPError.disconnected }
        return try await client.readDemoMedia(assetID)
    }

    private func receiveLive(_ event: ACPEvent) {
        let sessionID = event.sessionID
        if case .agentActivity = event, chats[sessionID]?.transcript.hasUnseenPrompt != true { return }
        let wasWorking = chats[sessionID]?.working == true
        chats[sessionID, default: ChatState()].receive(event, localSender: localSender)
        recordActivityDate(sessionID)
        switch event {
        case .message, .photo, .assistantProgress:
            loadedHistoryCheckpoints.removeValue(forKey: sessionID)
            loadedHistoryUpdateCounts.removeValue(forKey: sessionID)
            attachmentDeliveries.removeValue(forKey: sessionID)?()
        case .tool, .contextCompaction:
            loadedHistoryCheckpoints.removeValue(forKey: sessionID)
            loadedHistoryUpdateCounts.removeValue(forKey: sessionID)
        case .turnActivity(_, let working, _, _):
            recordWorkingState(sessionID)
            if working {
                observedReconciliations.removeValue(forKey: sessionID)?.task.cancel()
            } else {
                if prompts[sessionID] == nil,
                   let reply = chats[sessionID]?.transcript.latestAssistantReply {
                    let replyDate = reply.timestamp ?? .now
                    if completedReplies[sessionID]?.preview != reply.preview || completedReplies[sessionID]?.date != replyDate {
                        completedReplies[sessionID] = CompletedReply(date: replyDate, preview: reply.preview)
                    }
                }
                lastSyncedAt = .now
                persistTranscriptSnapshot(for: sessionID)
                persistShellSnapshot()
            }
            drainQueue(in: sessionID)
            if wasWorking && !working && prompts[sessionID] == nil {
                scheduleObservedTurnReconciliation(for: sessionID)
            }
        case .permission, .permissionClosed:
            recordApprovalState(sessionID)
        default:
            break
        }
    }

    private func scheduleObservedTurnReconciliation(for sessionID: String) {
        guard let client,
              let chat = chats[sessionID],
              chat.loaded, !chat.loading, !chat.working, !chat.submittingPrompt, !chat.preparingPrompt,
              prompts[sessionID] == nil else { return }
        observedReconciliations.removeValue(forKey: sessionID)?.task.cancel()
        let cwd = sessions.first { $0.id == sessionID }?.cwd ?? target.cwd
        let token = takeTaskToken()
        let task = Task { [weak self] in
            defer {
                if let self, self.observedReconciliations[sessionID]?.token == token {
                    self.observedReconciliations.removeValue(forKey: sessionID)
                }
            }
            let cached = await self?.readCachedHistoryAsync(sessionID)
            guard self?.client === client, !Task.isCancelled else { return }
            let opened: OpenedSession?
            do {
                opened = try await client.fastResumeHistory(
                    sessionID: sessionID,
                    cwd: cwd,
                    cachedHistory: cached
                )
            } catch ACPError.historyIncomplete {
                if let self, self.client === client {
                    self.evictCachedHistory(for: sessionID)
                }
                return
            } catch {
                return
            }
            guard let self, let opened, self.client === client, !Task.isCancelled else { return }
            self.applyObservedTurnReconciliation(opened, previousCachedCheckpoint: cached?.checkpoint)
        }
        observedReconciliations[sessionID] = (token, task)
    }

    private func applyObservedTurnReconciliation(
        _ opened: OpenedSession,
        previousCachedCheckpoint: ChatHistoryCheckpoint?
    ) {
        let sessionID = opened.id
        guard opened.observedTurnWorking != true,
              !opened.reusedCachedHistoryUnchanged,
              var chat = chats[sessionID],
              chat.loaded, !chat.loading, !chat.working, !chat.submittingPrompt, !chat.preparingPrompt,
              prompts[sessionID] == nil else { return }
        let previous = chat.transcript
        var reconciledChat = chat
        reconciledChat.transcript = Transcript()
        for event in opened.events {
            reconciledChat.receive(event, replaying: true, localSender: localSender)
        }
        reconciledChat.transcript.restorePhotos(from: photoStore, in: sessionID)
        let reconciledMessages = reconciledChat.transcript.entries.count { $0.isConversationMessage }
        let existingMessages = previous.entries.count { $0.isConversationMessage }
        guard reconciledMessages >= existingMessages else { return }
        if let snapshot = opened.historySnapshot {
            cachedHistorySnapshots[sessionID] = snapshot
            if snapshot.checkpoint != previousCachedCheckpoint {
                let writtenAt = Date.now
                historyCache?.write(snapshot, chat: sessionID, writtenAt: writtenAt)
                cachedHistoryModifiedAt[sessionID] = writtenAt
            }
        }
        reconciledChat.transcript.preserveEntryIDs(from: previous)
        chat.transcript = reconciledChat.transcript
        if let options = opened.configOptions { chat.configOptions = options }
        chat.reportedModelName = opened.reportedModelName
        chats[sessionID] = chat
        loadedHistoryCheckpoints[sessionID] = opened.historySnapshot?.checkpoint
        loadedHistoryUpdateCounts[sessionID] = opened.historySnapshot?.updates.count
        if let reply = chat.transcript.latestAssistantReply {
            let replyDate = reply.timestamp ?? .now
            if completedReplies[sessionID]?.preview != reply.preview || completedReplies[sessionID]?.date != replyDate {
                completedReplies[sessionID] = CompletedReply(date: replyDate, preview: reply.preview)
            }
        }
        lastSyncedAt = .now
        persistTranscriptSnapshot(for: sessionID)
        persistShellSnapshot()
    }

    /// Reconcile an already-loaded chat against the host after returning from background,
    /// tapping a completion notification, or re-entering a chat that still looks working.
    public func reconcileLoadedSession(
        _ sessionID: String,
        expectCompletedReply: Bool = false,
        force: Bool = false
    ) async {
        guard !Task.isCancelled,
              let client,
              let chat = chats[sessionID],
              chat.loaded, !chat.loading else { return }
        if !force && !expectCompletedReply && chat.submittingPrompt,
           let started = chat.turnStartedAt,
           Date.now.timeIntervalSince(started) < 2 {
            return
        }
        if let existing = liveReconciliations[sessionID]?.task {
            await existing.value
            if !expectCompletedReply { return }
            guard !Task.isCancelled, self.client === client,
                  let current = chats[sessionID], current.loaded, !current.loading,
                  current.working else { return }
        }
        observedReconciliations.removeValue(forKey: sessionID)?.task.cancel()
        let cwd = sessions.first { $0.id == sessionID }?.cwd ?? target.cwd
        let cached = await readCachedHistoryAsync(sessionID)
        guard !Task.isCancelled, self.client === client else { return }
        let token = takeTaskToken()
        let task = Task { [weak self] in
            defer {
                if let self, self.liveReconciliations[sessionID]?.token == token {
                    self.liveReconciliations.removeValue(forKey: sessionID)
                }
            }
            let opened: OpenedSession?
            do {
                if let fast = try await client.fastResumeHistory(
                    sessionID: sessionID,
                    cwd: cwd,
                    cachedHistory: cached
                ) {
                    opened = fast
                } else if await !client.supportsFastResume(),
                          let self, self.client === client,
                          let current = self.chats[sessionID],
                          current.loaded, !current.loading,
                          (current.working && self.prompts[sessionID] == nil) || expectCompletedReply {
                    opened = try await client.load(sessionID: sessionID, cwd: cwd)
                } else {
                    opened = nil
                }
            } catch ACPError.historyIncomplete {
                guard let self, self.client === client, !Task.isCancelled else { return }
                self.evictCachedHistory(for: sessionID)
                if let current = self.chats[sessionID],
                   current.loaded, !current.loading,
                   (current.working && self.prompts[sessionID] == nil) || expectCompletedReply {
                    opened = try? await client.load(sessionID: sessionID, cwd: cwd)
                } else {
                    return
                }
            } catch {
                return
            }
            guard let self, let opened, self.client === client, !Task.isCancelled else { return }
            self.applyLiveSessionReconciliation(
                opened,
                previousCachedCheckpoint: cached?.checkpoint,
                expectCompletedReply: expectCompletedReply
            )
        }
        liveReconciliations[sessionID] = (token, task)
        await task.value
    }

    private func applyLiveSessionReconciliation(
        _ opened: OpenedSession,
        previousCachedCheckpoint: ChatHistoryCheckpoint?,
        expectCompletedReply: Bool
    ) {
        let sessionID = opened.id
        let checkpointChanged = opened.historySnapshot?.checkpoint != previousCachedCheckpoint
        guard var chat = chats[sessionID], chat.loaded, !chat.loading else { return }

        // Host confirmed a turn is still active: keep live state and history cache untouched.
        if opened.observedTurnWorking == true {
            return
        }

        let previous = chat.transcript
        let previousReply = previous.latestAssistantReply
        var updatedTranscript: Transcript?
        if !opened.reusedCachedHistoryUnchanged, !opened.events.isEmpty {
            var reconciledChat = chat
            reconciledChat.submittingPrompt = false
            reconciledChat.agentWorking = false
            reconciledChat.transcript = Transcript()
            for event in opened.events {
                reconciledChat.receive(event, replaying: true, localSender: localSender)
            }
            reconciledChat.transcript.restorePhotos(from: photoStore, in: sessionID)
            let reconciledMessages = reconciledChat.transcript.entries.count { $0.isConversationMessage }
            let existingMessages = previous.entries.count { $0.isConversationMessage }
            if reconciledMessages >= existingMessages {
                reconciledChat.transcript.preserveEntryIDs(from: previous)
                updatedTranscript = reconciledChat.transcript
            }
        }

        let candidateTranscript = updatedTranscript ?? previous
        let newReply = candidateTranscript.latestAssistantReply
        let replyAdvanced = newReply != nil && (
            previousReply == nil
                || previousReply?.key != newReply?.key
                || previousReply?.preview != newReply?.preview
        )
        let endsWithAssistantReply: Bool = {
            guard let last = candidateTranscript.entries.last(where: \.isConversationMessage) else { return false }
            if case .message(.assistant, _) = last.content {
                return true
            }
            return false
        }()

        let hasPendingPrompt = prompts[sessionID] != nil || chat.submittingPrompt
        let hostRecordedCompletedTurn = endsWithAssistantReply && (replyAdvanced || checkpointChanged)
        let shouldClearOrphanedPrompt = hasPendingPrompt && (
            opened.observedTurnWorking == false
                || (opened.observedTurnWorking == nil && (
                    hostRecordedCompletedTurn
                        || (expectCompletedReply && (checkpointChanged || endsWithAssistantReply))
                ))
        )
        let shouldClearObservedWorking = !hasPendingPrompt && chat.agentWorking && opened.observedTurnWorking != true

        if shouldClearOrphanedPrompt {
            reconciledOrphanedPrompts.insert(sessionID)
            prompts.removeValue(forKey: sessionID)?.cancel()
            attachmentDeliveries.removeValue(forKey: sessionID)
            chat.sendingQueuedID = nil
            chat.submittingPrompt = false
            chat.sendingAttachmentDraft = false
            chat.stopping = false
            chat.preparingPrompt = false
            chat.agentWorking = false
            chat.steerAdmissionID = nil
            chat.turnStartedAt = nil
            chat.preservedTurnStartedAt = nil
            chat.preservedSteerAdmissionID = nil
            chat.turnStartIsAuthoritative = false
        } else if shouldClearObservedWorking {
            chat.agentWorking = false
            chat.steerAdmissionID = nil
            chat.turnStartedAt = nil
            chat.preservedTurnStartedAt = nil
            chat.preservedSteerAdmissionID = nil
            chat.turnStartIsAuthoritative = false
        }

        var changed = shouldClearOrphanedPrompt || shouldClearObservedWorking
        if let updatedTranscript, !chat.working {
            chat.transcript = updatedTranscript
            chat.transcript.finishPrompt()
            chat.notificationReply = nil
            chat.replyTimedOut = false
            chat.uncertainFollowUp = nil
            changed = true
        } else if shouldClearOrphanedPrompt || shouldClearObservedWorking {
            chat.transcript.finishPrompt()
            chat.notificationReply = nil
        }

        guard changed else { return }
        if let options = opened.configOptions { chat.configOptions = options }
        chat.reportedModelName = opened.reportedModelName
        chats[sessionID] = chat
        if updatedTranscript != nil, !chat.working {
            if let snapshot = opened.historySnapshot {
                cachedHistorySnapshots[sessionID] = snapshot
                if checkpointChanged {
                    let writtenAt = Date.now
                    historyCache?.write(snapshot, chat: sessionID, writtenAt: writtenAt)
                    cachedHistoryModifiedAt[sessionID] = writtenAt
                }
            }
            loadedHistoryCheckpoints[sessionID] = opened.historySnapshot?.checkpoint
            loadedHistoryUpdateCounts[sessionID] = opened.historySnapshot?.updates.count
        }
        recordWorkingState(sessionID)
        recordActivityDate(sessionID)
        if let reply = chat.transcript.latestAssistantReply {
            let replyDate = reply.timestamp ?? .now
            if completedReplies[sessionID]?.preview != reply.preview || completedReplies[sessionID]?.date != replyDate {
                completedReplies[sessionID] = CompletedReply(date: replyDate, preview: reply.preview)
            }
        }
        lastSyncedAt = .now
        persistTranscriptSnapshot(for: sessionID)
        persistShellSnapshot()
        drainQueue(in: sessionID)
    }

    private func recordWorkingState(_ sessionID: String) {
        if chats[sessionID]?.working == true {
            if !workingChats.contains(sessionID) { workingChats.insert(sessionID) }
        } else if workingChats.contains(sessionID) {
            workingChats.remove(sessionID)
        }
    }

    private func recordApprovalState(_ sessionID: String) {
        if chats[sessionID]?.permissions.isEmpty != false {
            if pendingApprovalSince[sessionID] != nil { pendingApprovalSince[sessionID] = nil }
        } else if pendingApprovalSince[sessionID] == nil {
            pendingApprovalSince[sessionID] = .now
        }
    }

    private func recordQueuedState(_ sessionID: String) {
        if chats[sessionID]?.queuedMessages.isEmpty == false {
            if !queuedChats.contains(sessionID) { queuedChats.insert(sessionID) }
        } else if queuedChats.contains(sessionID) {
            queuedChats.remove(sessionID)
        }
    }

    private func recordActivityDate(_ sessionID: String) {
        guard let date = chats[sessionID]?.availableHistory.latestActivityTimestamp else { return }
        if sessionActivityDates[sessionID] != date {
            sessionActivityDates[sessionID] = date
        }
    }

    private func markLoaded(_ opened: OpenedSession, snapshotSavedAt: Date = .now) {
        reconnectAttempt = 0
        connectionPhase = .connected
        lastSyncedAt = .now
        localSender = opened.localSender
        var chat = chats[opened.id] ?? ChatState()
        let previous = chat.availableHistory
        let previousReply = previous.latestAssistantReply
        let previousHadHistory = !previous.entries.isEmpty
        let previousCachedPreview = cachedSessionMetadata[opened.id]?.lastMessagePreview
        let reusedHydratedTranscript =
            opened.reusedCachedHistoryUnchanged
            && opened.events.isEmpty
            && opened.historySnapshot != nil
            && hydratedHistoryCheckpoints[opened.id] == opened.historySnapshot?.checkpoint
            && hydratedHistoryUpdateCounts[opened.id] == opened.historySnapshot?.updates.count
            && chat.provisionalTranscript != nil
        let reusedHydratedDelta =
            !reusedHydratedTranscript
            && opened.reusedCachedHistoryDeltaBase != nil
            && hydratedHistoryCheckpoints[opened.id] == opened.reusedCachedHistoryDeltaBase
            && hydratedHistoryUpdateCounts[opened.id] == opened.reusedCachedHistoryDeltaBaseUpdateCount
            && chat.provisionalTranscript != nil
        if reusedHydratedTranscript, var hydrated = chat.provisionalTranscript {
            if let preview = chat.notificationReply {
                _ = hydrated.adoptReplyPreview(preview.entry, complete: preview.complete)
            }
            chat.transcript = hydrated
            chat.provisionalTranscript = nil
            chat.notificationReply = nil
            chat.replyTimedOut = false
            chat.uncertainFollowUp = nil
        } else if reusedHydratedDelta, var hydrated = chat.provisionalTranscript {
            hydrated.closeOpenMessage()
            chat.transcript = hydrated
            chat.provisionalTranscript = nil
            chat.replyTimedOut = false
            for event in opened.events { chat.receive(event, replaying: true, localSender: localSender) }
            if !chat.replyTimedOut { chat.uncertainFollowUp = nil }
            chat.transcript.restorePhotos(from: photoStore, in: opened.id)
            if let preview = chat.notificationReply {
                _ = chat.transcript.adoptReplyPreview(preview.entry, complete: preview.complete)
            }
            chat.notificationReply = nil
        } else {
            chat.transcript = Transcript()
            chat.provisionalTranscript = nil
            chat.replyTimedOut = false
            let replayEvents: [ACPEvent]
            if let snapshot = opened.historySnapshot,
               (opened.reusedCachedHistoryUnchanged && opened.events.isEmpty)
                || opened.reusedCachedHistoryDeltaBase != nil {
                replayEvents = ACPClient.historyEvents(snapshot.updates, sessionID: opened.id)
            } else {
                replayEvents = opened.events
            }
            for event in replayEvents { chat.receive(event, replaying: true, localSender: localSender) }
            if !chat.replyTimedOut { chat.uncertainFollowUp = nil }
            chat.transcript.restorePhotos(from: photoStore, in: opened.id)
            chat.transcript.preserveEntryIDs(from: previous)
            if let preview = chat.notificationReply {
                _ = chat.transcript.adoptReplyPreview(preview.entry, complete: preview.complete)
            }
            chat.notificationReply = nil
        }
        hydratedHistoryCheckpoints.removeValue(forKey: opened.id)
        hydratedHistoryUpdateCounts.removeValue(forKey: opened.id)
        if chat.agentWorking {
            chat.transcript.beginObservedTurn()
            if !chat.turnStartIsAuthoritative, chat.preservedTurnStartedAt == nil,
               let inferred = chat.inferredPendingTurnStart() {
                chat.turnStartedAt = inferred
                chat.preservedTurnStartedAt = inferred
            }
        }
        if let options = opened.configOptions { chat.configOptions = options }
        chat.reportedModelName = opened.reportedModelName
        chat.acceptsImages = opened.acceptsImages
        chat.supportsDictation = opened.supportsDictation
        chat.supportsAntigravityDictation = opened.supportsAntigravityDictation
        chat.supportsAntigravityCall = opened.supportsAntigravityCall
        chat.supportsSteering = opened.supportsSteering
        chat.supportsSteeringAttachments = opened.supportsSteeringAttachments
        chat.supportsUsage = opened.supportsUsage
        chat.loaded = true
        chat.connectionLost = false
        if !chat.queuedMessages.isEmpty, chat.queuedMessages.allSatisfy(\.waitingForConnection) {
            chat.queuePaused = false
        }
        chats[opened.id] = chat
        loadedHistoryCheckpoints[opened.id] = opened.historySnapshot?.checkpoint
        loadedHistoryUpdateCounts[opened.id] = opened.historySnapshot?.updates.count
        recordWorkingState(opened.id)
        recordApprovalState(opened.id)
        recordQueuedState(opened.id)
        recordActivityDate(opened.id)
        var observedTurnFinishedDuringLoad = false
        for event in liveEventsDuringLoad.removeValue(forKey: opened.id) ?? [] {
            let wasWorking = chats[opened.id]?.working == true
            receiveLive(event)
            if wasWorking, case .turnActivity(_, false, _, _) = event {
                observedTurnFinishedDuringLoad = true
            }
        }
        if chats[opened.id]?.working != true {
            chats[opened.id]?.preservedTurnStartedAt = nil
            chats[opened.id]?.preservedSteerAdmissionID = nil
            chats[opened.id]?.turnStartIsAuthoritative = false
        }
        chats[opened.id]?.loading = false
        if observedTurnFinishedDuringLoad && chats[opened.id]?.working != true && prompts[opened.id] == nil {
            scheduleObservedTurnReconciliation(for: opened.id)
        }
        if let newReply = chats[opened.id]?.transcript.latestAssistantReply {
            let changedFromTranscript = previousHadHistory
                && previousReply?.key != newReply.key
                && previousReply?.preview != newReply.preview
            let changedFromCachedPreview = !previousHadHistory
                && previousCachedPreview != nil
                && previousCachedPreview != newReply.preview
            if changedFromTranscript || changedFromCachedPreview {
                let replyDate = newReply.timestamp
                    ?? sessions.first(where: { $0.id == opened.id })?.updatedAt
                    ?? snapshotSavedAt
                completedReplies[opened.id] = CompletedReply(date: replyDate, preview: newReply.preview)
            }
        }
        if !reusedHydratedTranscript
            || (!persistedSnapshotTranscripts.contains(opened.id) && snapshotCache?.hasTranscript(for: opened.id) != true) {
            persistTranscriptSnapshot(for: opened.id, savedAt: snapshotSavedAt)
        }
        persistShellSnapshot()
        drainQueue(in: opened.id)
    }
}

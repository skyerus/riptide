import Observation
import RiptideCore
import SwiftUI

@MainActor @Observable
final class CodexWorkspaceSession {
    private let endpoint: CodexLocalEndpoint
    private let startLocation: CodexChatStartLocation?
    private let initialApprovalPolicy: CodexInitialApprovalPolicy?
    let workspaceID: String
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var historyDetailsTask: Task<Void, Never>?
    @ObservationIgnored private var deferredHistoryTurnIDs = Set<String>()
    @ObservationIgnored private var compactActiveTurnID: String?
    @ObservationIgnored private var showingSavedHistory = false
    @ObservationIgnored private weak var workspace: WorkspaceState?
    private(set) var chat: CodexChatSummary?
    private(set) var workingDirectory: String?
    private(set) var client: CodexLiveClient?
    private(set) var turns: [CodexTranscriptTurn] = []
    private(set) var activeTurnID: String?
    private(set) var activeTurnStartedAt: Date?
    private(set) var approvals: [CodexChatApproval] = []
    private(set) var responding = Set<UUID>()
    private(set) var approvalAuthenticationIssues: [UUID: String] = [:]
    private(set) var ready = false
    private(set) var isReadOnly = false
    private(set) var stopping = false
    private(set) var sending = false
    private(set) var configOptions: [SessionConfigOption] = []
    private(set) var context: ContextUsage?
    private(set) var subscriptionUsage: SubscriptionUsageSnapshot?
    private(set) var configuring = false
    private(set) var configError: String?
    private(set) var queuedMessages: [QueuedChatMessage] = []
    private(set) var sendingQueuedID: UUID?
    private(set) var queuePaused = false
    private(set) var issue: String?
    private(set) var sendIssue: String?
    private(set) var hasOlderTurns = false
    private(set) var loadingOlderTurns = false
    private(set) var historyIssue: String?
    private(set) var historyDetailsFailed = false
    private(set) var collaborationMode: CodexCollaborationMode = .standard
    private(set) var planAvailable = false
    private(set) var goal: CodexChatGoal?
    private(set) var goalsAvailable = false
    private(set) var workflowBusy = false
    private(set) var workflowIssue: String?
    private var workflowTurnID: String?
    private var lastCompletedTurnID: String?
    private var unscopedTurnID: String?
    private(set) var requiresOpeningCreatedChat = false

    var locator: WorkspaceChatID? { chat.map { .init(workspace: workspaceID, chat: $0.id) } }
    var working: Bool { activeTurnID != nil }
    var queuesDuringTurn: Bool { working && activeTurnID == workflowTurnID }
    var canManageWorkflow: Bool { ready && !sending && !stopping && !configuring && !workflowBusy }
    var canStartWorkflow: Bool { canManageWorkflow && !working }
    var progress: CodexTurnProgress {
        if let activeTurnID { return turns.last { $0.id == activeTurnID }?.progress ?? .init() }
        return turns.last?.progress ?? .init()
    }
    var needsConnection: Bool {
        working || sending || workflowBusy || loadingOlderTurns || !queuedMessages.isEmpty || !approvals.isEmpty
            || !ready && !isReadOnly && listener != nil
    }

    init(endpoint: CodexLocalEndpoint, chat: CodexChatSummary?, workspaceID: String, workspace: WorkspaceState,
         startLocation: CodexChatStartLocation? = nil, initialApprovalPolicy: CodexInitialApprovalPolicy? = nil) {
        self.endpoint = endpoint
        self.startLocation = startLocation
        self.initialApprovalPolicy = initialApprovalPolicy
        self.chat = chat
        workingDirectory = chat?.workingDirectory
        self.workspaceID = workspaceID
        self.workspace = workspace
    }

    deinit {
        listener?.cancel()
        historyDetailsTask?.cancel()
    }

    func showSavedHistory() {
        showingSavedHistory = true
        start()
        loadHistoryDetails()
    }

    func hideSavedHistory() {
        showingSavedHistory = false
        cancelHistoryDetails()
    }

    func updateChatSummary(_ summary: CodexChatSummary) {
        if chat?.id == summary.id {
            chat = summary
            workingDirectory = summary.workingDirectory ?? workingDirectory
        }
    }

    func start() {
        guard listener == nil, !requiresOpeningCreatedChat else { return }
        let peer = endpoint.makeClient()
        let existing = chat
        let preferCompactHistory = showingSavedHistory
        let revision = workspace?.codexCatalogRevision(for: workspaceID)
        let startLocation = startLocation
        let initialApprovalPolicy = initialApprovalPolicy
        client = peer
        issue = nil
        isReadOnly = false
        listener = Task { [weak self] in
            do {
                var canWrite = true
                if let existing {
                    let snapshot = try await peer.openSavedChat(existing.id, preferCompactHistory: preferCompactHistory) { [weak self] history in
                        await self?.showHistory(history, peer: peer)
                    }
                    try Task.checkCancellation()
                    self?.setSnapshot(snapshot, peer: peer, revision: revision)
                    canWrite = !snapshot.isReadOnly
                } else {
                    let created = try await peer.createSavedChat(at: startLocation, approvalPolicy: initialApprovalPolicy)
                    try Task.checkCancellation()
                    self?.setChat(created, peer: peer, revision: revision)
                }
                if canWrite { self?.connected(peer) }
                self?.loadHistoryDetails()
                let discovery = canWrite ? Task { await peer.discoverSavedChatConfiguration() } : nil
                let workflowDiscovery = canWrite ? Task { await peer.discoverSavedChatWorkflow() } : nil
                defer {
                    discovery?.cancel()
                    workflowDiscovery?.cancel()
                }
                for try await event in peer.chatEvents {
                    guard let self, !Task.isCancelled, self.client === peer else { break }
                    if canWrite { self.apply(event) }
                }
                self?.finished(peer, message: Task.isCancelled ? nil : "Connection closed.")
            } catch {
                let codexError = error as? CodexLiveError
                if codexError == .initialApprovalPolicyMismatch {
                    self?.requiresOpeningCreatedChat = true
                }
                if codexError == .wrongWorkspace || codexError == .accountChanged, let self, self.client === peer {
                    self.turns = []
                    self.hasOlderTurns = false
                }
                self?.finished(peer, message: Task.isCancelled ? nil : error.localizedDescription)
            }
            await peer.close()
        }
    }

    func reconnect() {
        if isReadOnly { detach() }
        start()
    }

    func detach() {
        let old = client
        clearHistoryDetails()
        listener?.cancel()
        listener = nil
        client = nil
        ready = false
        loadingOlderTurns = false
        setActiveTurn(nil)
        stopping = false
        sending = false
        clearConfiguration()
        clearWorkflow()
        sendingQueuedID = nil
        queuePaused = !queuedMessages.isEmpty
        clearApprovals()
        publishAttention()
        if let old { Task { await old.close() } }
    }

    func composerTools() async throws -> CodexComposerToolCatalog {
        guard let client, ready else { throw CodexLiveError.connectionClosed }
        let catalog = try await client.savedChatComposerTools()
        guard self.client === client else { throw CodexLiveError.connectionClosed }
        return catalog
    }

    func reportSteeringUnavailable(_ message: String) {
        sendIssue = message
    }

    func enqueue(_ text: String, attachments: [ChatAttachment] = [], tools: [CodexComposerTool] = []) {
        sendIssue = nil
        queuedMessages.append(QueuedChatMessage(text: text, attachments: attachments, codexTools: tools))
        drainQueue()
    }

    func removeQueuedMessage(_ id: UUID) {
        guard id != sendingQueuedID else { return }
        queuedMessages.removeAll { $0.id == id }
        if queuedMessages.isEmpty { queuePaused = false }
    }

    func resumeQueue() {
        queuePaused = false
        drainQueue()
    }

    private func drainQueue() {
        guard canStartWorkflow, !queuePaused, !queuedMessages.isEmpty else { return }
        Task {
            guard canStartWorkflow, !queuePaused, let message = queuedMessages.first else { return }
            await send(message.text, attachments: message.attachments, tools: message.codexTools, queuedID: message.id)
        }
    }

    @discardableResult
    func send(_ text: String, attachments: [ChatAttachment] = [], tools: [CodexComposerTool] = [],
              queuedID: UUID? = nil, expectedSteeringTurnID: String? = nil) async -> CodexMessageDelivery? {
        guard let client, canManageWorkflow, !queuesDuringTurn, queuedID == nil || !working,
              !text.isEmpty || !attachments.isEmpty || !tools.isEmpty else { return nil }
        if let expectedSteeringTurnID, activeTurnID != expectedSteeringTurnID {
            sendIssue = "The Codex turn changed. Your follow-up is still in the composer."
            return nil
        }
        sending = true
        sendingQueuedID = queuedID
        sendIssue = nil
        defer {
            if self.client === client {
                sending = false
                sendingQueuedID = nil
                drainQueue()
            }
        }
        do {
            let previousTurnID = activeTurnID
            let delivery = try await client.sendToSavedChat(text, attachments: attachments, tools: tools,
                                                           startOnly: queuedID != nil, expectedSteeringTurnID: expectedSteeringTurnID)
            guard self.client === client else { return nil }
            if case .started(let id) = delivery, activeTurnID == nil || activeTurnID == previousTurnID,
               lastCompletedTurnID != id {
                apply(.turnStarted(id, startedAt: nil))
            }
            if let queuedID { queuedMessages.removeAll { $0.id == queuedID } }
            return delivery
        } catch {
            guard self.client === client else { return nil }
            if queuedID != nil { queuePaused = true }
            sendIssue = error.localizedDescription
            return nil
        }
    }

    var editableLatestPrompt: CodexPromptEditTarget? {
        guard canStartWorkflow, let locator, let workspace,
              !workspace.isCodexArchived(locator), !workspace.managingCodexChats.contains(locator),
              let latest = turns.last else { return nil }
        let prompts = latest.messages.filter { $0.role == .user }
        guard prompts.count == 1, let prompt = prompts.first, prompt.isPlainTextPrompt else { return nil }
        return CodexPromptEditTarget(
            turnID: latest.id,
            messageID: prompt.id,
            text: AssistantCitation.contractToDraftLinks(prompt.text)
        )
    }

    func addPromptRevision(_ prompt: CodexPromptEditTarget, text: String) throws {
        guard let source = locator, let workspace, prompt == editableLatestPrompt,
              workspace.visibleChat == source else {
            throw CodexLiveError.rejected("The chat has changed. Open its latest prompt to try again.")
        }
        let revision = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revision.isEmpty else { return }
        let draft = workspace.drafts[source]
        workspace.drafts[source] = draft.isEmpty ? revision : draft + "\n\n" + revision
    }

    func setConfigOption(_ id: String, value: String) async -> Bool {
        guard let client, canStartWorkflow else { return false }
        configuring = true
        configError = nil
        defer {
            if self.client === client {
                configuring = false
                drainQueue()
            }
        }
        do {
            let options = try await client.setSavedChatConfigOption(id, value: value)
            guard self.client === client else { return false }
            configOptions = options
            return options.contains { $0.id == id && $0.currentValue == value }
        } catch {
            if self.client === client { configError = error.localizedDescription }
            return false
        }
    }

    func loadHistoryDetails() {
        guard showingSavedHistory, let peer = client, let chatID = chat?.id, ready || isReadOnly,
              !deferredHistoryTurnIDs.isEmpty, historyDetailsTask == nil else { return }
        let detailClient = endpoint.makeClient()
        let turnIDs = deferredHistoryTurnIDs
        let readOnly = isReadOnly
        historyDetailsFailed = false
        historyDetailsTask = Task { [weak self] in
            do {
                let details = try await detailClient.readSavedChatOpeningDetails(chatID, turnIDs: turnIDs, readOnly: readOnly)
                guard let self, !Task.isCancelled,
                      self.client === peer, self.chat?.id == chatID else { return }
                self.mergeHistoryDetails(details)
                self.historyDetailsTask = nil
                self.historyDetailsFailed = !self.deferredHistoryTurnIDs.isDisjoint(with: turnIDs)
                if !self.historyDetailsFailed { self.loadHistoryDetails() }
            } catch {
                guard let self, !Task.isCancelled,
                      self.client === peer, self.chat?.id == chatID else { return }
                if let scopeError = error as? CodexLiveError, scopeError == .wrongWorkspace || scopeError == .accountChanged {
                    self.turns = []
                    self.hasOlderTurns = false
                    self.finished(peer, message: scopeError.localizedDescription)
                    await peer.close()
                    return
                }
                self.historyDetailsTask = nil
                self.historyDetailsFailed = !self.deferredHistoryTurnIDs.isEmpty
            }
        }
    }

    private func mergeHistoryDetails(_ details: [CodexTranscriptTurn]) {
        let indexed = Dictionary(details.map { ($0.id, $0) }, uniquingKeysWith: { existing, _ in existing })
        // Only replace untouched opening turns. Pagination and live turns may have changed the array since opening.
        turns = turns.map { turn in
            guard deferredHistoryTurnIDs.contains(turn.id), var detail = indexed[turn.id] else { return turn }
            if let diff = turn.turnDiff { detail.updateDiff(diff) }
            deferredHistoryTurnIDs.remove(turn.id)
            return detail
        }
    }

    private func cancelHistoryDetails() {
        historyDetailsTask?.cancel()
        historyDetailsTask = nil
    }

    private func clearHistoryDetails() {
        cancelHistoryDetails()
        deferredHistoryTurnIDs.removeAll()
        compactActiveTurnID = nil
        historyDetailsFailed = false
    }

    func loadOlderTurns() async {
        guard let client, ready || isReadOnly, hasOlderTurns, !loadingOlderTurns else { return }
        loadingOlderTurns = true
        historyIssue = nil
        defer { if self.client === client { loadingOlderTurns = false } }
        do {
            let page = try await client.loadOlderSavedChatTurns()
            guard self.client === client else { return }
            var existing = Set(turns.map(\.id))
            turns.insert(contentsOf: page.turns.filter { existing.insert($0.id).inserted }, at: 0)
            hasOlderTurns = page.hasOlderTurns
        } catch {
            if self.client === client, !Task.isCancelled { historyIssue = error.localizedDescription }
        }
    }

    func setPlanMode(_ enabled: Bool) async {
        guard canStartWorkflow, planAvailable else { return }
        _ = await runWorkflow { client in
            try await client.setSavedChatMode(enabled ? .plan : .standard)
            return nil
        }
    }

    func changeGoal(_ action: CodexGoalAction) async -> Bool {
        guard goalsAvailable else { return false }
        return await runWorkflow { client in
            try await client.changeSavedChatGoal(action)
            return nil
        }
    }

    func compactContext() async {
        guard canStartWorkflow else { return }
        _ = await runWorkflow { try await $0.compactSavedChat() }
    }

    func startReview(_ target: CodexInlineReviewTarget) async -> Bool {
        guard canStartWorkflow else { return false }
        return await runWorkflow { try await $0.startSavedChatReview(target) }
    }

    func rateLimits() async throws -> [CodexRateLimit] {
        guard ready, let client else { throw CodexLiveError.connectionClosed }
        let limits = try await client.savedChatRateLimits()
        guard self.client === client else { throw CodexLiveError.connectionClosed }
        return limits
    }

    func loadSubscriptionUsage() async throws -> SubscriptionUsageSnapshot {
        guard ready, let client else { throw CodexLiveError.connectionClosed }
        let snapshot = try await client.savedChatSubscriptionUsage()
        guard self.client === client else { throw CodexLiveError.connectionClosed }
        subscriptionUsage = snapshot
        return snapshot
    }

    func dismissWorkflowIssue() { workflowIssue = nil }

    private func runWorkflow(_ operation: (CodexLiveClient) async throws -> String?) async -> Bool {
        guard let client, canManageWorkflow else { return false }
        workflowBusy = true
        workflowIssue = nil
        defer {
            if self.client === client {
                workflowBusy = false
                drainQueue()
            }
        }
        do {
            let turnID = try await operation(client)
            guard self.client === client else { return false }
            if let turnID, lastCompletedTurnID != turnID, activeTurnID == nil || activeTurnID == turnID {
                apply(.turnStarted(turnID, startedAt: nil))
                workflowTurnID = turnID
            }
            return true
        } catch {
            if self.client === client, !Task.isCancelled { workflowIssue = error.localizedDescription }
            return false
        }
    }

    private func clearWorkflow() {
        loadingOlderTurns = false
        historyIssue = nil
        collaborationMode = .standard
        planAvailable = false
        goal = nil
        goalsAvailable = false
        workflowBusy = false
        workflowIssue = nil
        workflowTurnID = nil
    }

    private func clearConfiguration() {
        configOptions = []
        context = nil
        configuring = false
        configError = nil
    }

    func answer(_ approval: CodexChatApproval, decision: CodexApprovalDecision) {
        guard let client, ready, !responding.contains(approval.id),
              let pending = approvals.first(where: { $0.id == approval.id }),
              pending.decisions.contains(decision) else { return }
        let authentication = CodexApprovalAuthentication.shared
        approvalAuthenticationIssues[approval.id] = nil
        if !decision.grantsAccess {
            authentication.cancel(approval.id)
            sendApproval(pending, decision: decision)
            return
        }
        guard let workspace, pending == approval, authentication.requestID == nil else { return }
        guard workspace.requiresCodexApprovalAuthentication else {
            sendApproval(approval, decision: decision)
            return
        }
        guard authentication.begin(approval.id) else { return }
        Task {
            do {
                try await authentication.authenticate(approval.id, decision: decision, endpoint: endpoint)
                guard self.client === client, ready, approvals.contains(approval) else { return }
                sendApproval(approval, decision: decision)
            } catch {
                guard self.client === client, ready, approvals.contains(approval),
                      !responding.contains(approval.id) else { return }
                approvalAuthenticationIssues[approval.id] = error.localizedDescription
            }
        }
    }

    private func sendApproval(_ approval: CodexChatApproval, decision: CodexApprovalDecision) {
        respond(to: approval) { try await $0.answer(approval, decision: decision) }
    }

    func answerInput(_ input: CodexChatApproval, values: [String: String]) {
        respond(to: input) { try await $0.answerInput(input, values: values) }
    }

    func interrupt() async {
        guard let client, working, !stopping else { return }
        stopping = true
        do { try await client.interruptSavedTurn() }
        catch {
            stopping = false
            issue = error.localizedDescription
        }
    }

    private func showHistory(_ history: [CodexTranscriptTurn], peer: CodexLiveClient) {
        guard client === peer, !ready, turns.isEmpty else { return }
        turns = history
    }

    private func setSnapshot(_ snapshot: CodexChatSnapshot, peer: CodexLiveClient, revision: Int?) {
        guard client === peer else { return }
        isReadOnly = snapshot.isReadOnly
        workingDirectory = snapshot.chat.workingDirectory ?? workingDirectory
        if let revision, workspace?.codexCatalogRevision(for: workspaceID) == revision,
           let locator, workspace?.isCodexArchived(locator) == false {
            let summary = snapshot.chat
            if summary.title != "Untitled chat" || summary.canHaveAttachedChats {
                workspace?.rememberCodexCatalog([summary], workspaceID: workspaceID, revision: revision)
            }
        }
        let previousDiffs = Dictionary(turns.compactMap { turn in turn.turnDiff.map { (turn.id, $0) } },
                                       uniquingKeysWith: { _, latest in latest })
        turns = snapshot.turns.map { turn in
            var turn = turn
            if let diff = previousDiffs[turn.id] { turn.updateDiff(diff) }
            return turn
        }
        setActiveTurn(snapshot.activeTurnID, startedAt: snapshot.activeTurnStartedAt)
        unscopedTurnID = nil
        hasOlderTurns = snapshot.hasOlderTurns
        compactActiveTurnID = snapshot.compactActiveTurnID
        if snapshot.hasDeferredHistoryDetails {
            deferredHistoryTurnIDs = Set(snapshot.turns.lazy.filter { $0.id != snapshot.activeTurnID }.map(\.id))
        }
        if let active = snapshot.turns.last(where: { $0.id == snapshot.activeTurnID }),
           active.isCompactingContext || active.isReviewing {
            workflowTurnID = active.id
        }
    }

    private func setChat(_ summary: CodexChatSummary, peer: CodexLiveClient, revision: Int?) {
        guard client === peer else { return }
        chat = summary
        workingDirectory = summary.workingDirectory
        workspace?.retain(self)
        if let revision { workspace?.rememberCodexCatalog([summary], workspaceID: workspaceID, revision: revision) }
    }

    private func connected(_ peer: CodexLiveClient) {
        guard client === peer else { return }
        ready = true
        publishAttention()
    }

    private func finished(_ peer: CodexLiveClient, message: String?) {
        guard client === peer else { return }
        clearHistoryDetails()
        listener = nil
        client = nil
        ready = false
        loadingOlderTurns = false
        setActiveTurn(nil)
        stopping = false
        clearConfiguration()
        clearWorkflow()
        sending = false
        sendingQueuedID = nil
        queuePaused = !queuedMessages.isEmpty
        clearApprovals()
        issue = message
        publishAttention()
    }

    private func respond(to request: CodexChatApproval, using action: @escaping @Sendable (CodexLiveClient) async throws -> Void) {
        guard let client, ready, responding.insert(request.id).inserted else { return }
        Task {
            do { try await action(client) }
            catch {
                guard self.client === client else { return }
                issue = error.localizedDescription
                responding.remove(request.id)
            }
        }
    }

    private func clearApprovals() {
        for approval in approvals { CodexApprovalAuthentication.shared.cancel(approval.id) }
        approvals = []
        responding = []
        approvalAuthenticationIssues = [:]
    }

    private func publishAttention() {
        guard let locator else { return }
        let reason: AttentionReason? = approvals.contains { !$0.isInput } ? .approval : approvals.isEmpty ? nil : .input
        workspace?.setCodexAttention(reason, chat: locator, connected: ready)
        workspace?.setCodexRunning(working, chat: locator)
    }

    private func setActiveTurn(_ id: String?, startedAt: Date? = nil) {
        let now = Date.now
        let previousStart = id == activeTurnID ? activeTurnStartedAt : nil
        activeTurnStartedAt = id == nil ? nil : min(startedAt ?? previousStart ?? now, now)
        activeTurnID = id
    }

    private func apply(_ event: CodexChatEvent) {
        switch event {
        case .message(let message, let turnID):
            turns[turnIndex(for: turnID)].upsert(message)
        case .fileChange(let change, let turnID):
            turns[turnIndex(for: turnID)].upsert(change)
        case .turnStarted(let id, let startedAt):
            deferredHistoryTurnIDs.remove(id)
            let alreadyActive = activeTurnID == id
            setActiveTurn(id, startedAt: startedAt)
            guard !alreadyActive else { return }
            workflowTurnID = nil
            stopping = false
            issue = nil
            publishAttention()
        case .approval(let approval):
            if let index = approvals.firstIndex(where: { $0.id == approval.id }) {
                if approvals[index] != approval {
                    CodexApprovalAuthentication.shared.cancel(approval.id)
                    approvalAuthenticationIssues[approval.id] = nil
                }
                approvals[index] = approval
            } else {
                approvals.append(approval)
            }
            publishAttention()
        case .approvalResolved(let id):
            CodexApprovalAuthentication.shared.cancel(id)
            approvals.removeAll { $0.id == id }
            responding.remove(id)
            approvalAuthenticationIssues[id] = nil
            publishAttention()
        case .progress(let update):
            if let activeTurnID { turns[turnIndex(for: activeTurnID)].apply(update) }
        case .configOptions(let options):
            configOptions = options
        case .context(let usage):
            context = usage
        case .collaborationMode(let mode, let available):
            collaborationMode = mode
            planAvailable = available
        case .goal(let goal):
            self.goal = goal
            goalsAvailable = true
        case .artifact(let artifact, let turn):
            turns[turnIndex(for: turn)].upsert(artifact)
        case .planDelta(let turn, let item, let text):
            turns[turnIndex(for: turn)].appendPlan(text, id: item)
        case .workflowTurn(let id):
            if id == activeTurnID { workflowTurnID = id }
        case .issue(let message):
            issue = message
        case .live(let update):
            switch update {
            case .assistantDelta(let turn, let item, let text):
                turns[turnIndex(for: turn)].appendReply(text, id: item)
            case .assistantCompleted(let turn, let message):
                turns[turnIndex(for: turn)].upsert(message)
            case .contextCompaction(let turn, let compaction):
                turns[turnIndex(for: turn)].upsert(compaction)
            case .completed(let turn, let status):
                if compactActiveTurnID == turn {
                    compactActiveTurnID = nil
                    deferredHistoryTurnIDs.insert(turn)
                    loadHistoryDetails()
                } else {
                    deferredHistoryTurnIDs.remove(turn)
                }
                lastCompletedTurnID = turn
                setActiveTurn(nil)
                workflowTurnID = nil
                publishAttention()
                stopping = false
                if status == "completed" { issue = nil }
                if status == "interrupted" { issue = "Turn stopped." }
                if status != "completed", !queuedMessages.isEmpty { queuePaused = true }
                if let index = turns.lastIndex(where: { $0.id == turn }) {
                    turns[index].finishStreaming()
                    if status == "completed", let reply = turns[index].replyText, let locator, let chat {
                        workspace?.receivedCodexReply(locator, title: chat.title, reply: reply)
                    }
                }
                workspace?.pruneCodexSessions()
                drainQueue()
            case .diff(let turn, let patch):
                turns[turnIndex(for: turn)].updateDiff(patch)
            case .context(_, let usage):
                context = usage
            case .output:
                break
            }
        }
    }

    private func turnIndex(for reportedID: String?) -> Int {
        let id: String
        if let reportedID {
            id = reportedID
        } else if let unscopedTurnID, turns.last?.id == unscopedTurnID {
            id = unscopedTurnID
        } else {
            id = UUID().uuidString
            unscopedTurnID = id
        }
        deferredHistoryTurnIDs.remove(id)
        if let index = turns.lastIndex(where: { $0.id == id }) { return index }
        turns.append(CodexTranscriptTurn(id: id))
        return turns.index(before: turns.endIndex)
    }
}

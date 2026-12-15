import RiptideCore
import SwiftUI

struct CodexMainChatScreen: View {
    let endpoint: CodexLocalEndpoint
    let workspaceID: String
    let showSideChats: (() -> Void)?
    @Environment(WorkspaceState.self) private var workspace
    @State private var initialChat: CodexChatSummary?
    @State private var resolved = false
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if resolved {
                CodexSavedChatScreen(endpoint: endpoint, initialChat: initialChat, workspaceID: workspaceID,
                                    isMainChat: true, showSideChats: showSideChats)
            } else if let failure {
                ContentUnavailableView {
                    Label("Chat unavailable", systemImage: "bubble.left")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { attempt += 1 }.buttonStyle(.borderedProminent)
                }
            } else {
                ChatHistorySkeleton()
            }
        }
        .navigationTitle("Main Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !resolved, let showSideChats {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        SideChatsButton(action: showSideChats)
                    } label: {
                        Label("Chat actions", systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("codex-chat-actions")
                }
            }
        }
        .task(id: attempt) { await resolve() }
    }

    private func resolve() async {
        guard !resolved else { return }
        if let id = workspace.mainChatID(for: workspaceID) {
            initialChat = CodexChatSummary(id: id, title: workspace.displayName(for: .init(workspace: workspaceID, chat: id)))
            resolved = true
            await refreshMainArchiveStatus(id)
            return
        }
        failure = nil
        let client = endpoint.makeClient()
        let revision = workspace.codexCatalogRevision(for: workspaceID)
        do {
            let chats = try await client.listSavedChats(maximumPages: 1)
            try Task.checkCancellation()
            workspace.rememberCodexCatalog(chats, workspaceID: workspaceID, revision: revision)
            if revision == workspace.codexCatalogRevision(for: workspaceID), let first = chats.first {
                workspace.useCodexMainChat(first.id, workspaceID: workspaceID)
            }
            if let id = workspace.mainChatID(for: workspaceID) {
                initialChat = chats.first { $0.id == id } ??
                    CodexChatSummary(id: id, title: workspace.displayName(for: .init(workspace: workspaceID, chat: id)))
            }
            resolved = true
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
        await client.close()
    }

    private func refreshMainArchiveStatus(_ mainID: String) async {
        let client = endpoint.makeClient()
        let revision = workspace.codexCatalogRevision(for: workspaceID)
        do {
            let current = try await client.listSavedChats(maximumPages: 1)
            try Task.checkCancellation()
            workspace.rememberCodexCatalog(current, workspaceID: workspaceID, revision: revision)
            if !current.contains(where: { $0.id == mainID }) {
                let archive = try await client.listSavedChats(archived: true)
                try Task.checkCancellation()
                workspace.rememberCodexArchive(archive, workspaceID: workspaceID, revision: revision)
            }
        } catch {
            // The saved chat can still open while its catalog is temporarily unavailable.
        }
        await client.close()
    }
}

struct CodexArchivedChatScreen: View {
    let endpoint: CodexLocalEndpoint
    let chat: WorkspaceVisit
    @Environment(\.dismiss) private var dismiss
    @State private var turns: [CodexTranscriptTurn]?
    @State private var olderCursor: String?
    @State private var seenCursors = Set<String>()
    @State private var loadingEarlierTurns = false
    @State private var historyIssue: String?
    @State private var failure: String?
    @State private var attempt = 0
    @State private var viewport = TranscriptViewport()

    var body: some View {
        Group {
            if let turns {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        Label("Archived", systemImage: "archivebox")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ChatTheme.muted)
                        if olderCursor != nil {
                            if loadingEarlierTurns {
                                ChatHistorySkeleton(compact: true)
                            } else {
                                Button {
                                    viewport.follow = TranscriptFollow(following: false)
                                    Task { await loadEarlierTurns() }
                                } label: {
                                    Label("Load Earlier Turns", systemImage: "arrow.up.clockwise")
                                }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("codex-archive-load-older")
                            }
                        }
                        if let historyIssue {
                            Text(historyIssue).font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(turns) { turn in
                            ForEach(turn.visibleEntries(isActive: false)) { entry in
                                switch entry {
                                case .message(let message): CodexTranscriptMessage(message: message)
                                case .contextCompaction(let compaction): ContextCompactionLine(compaction: compaction)
                                case .artifact(let artifact): CodexTranscriptArtifact(artifact: artifact)
                                }
                            }
                        }
                        if turns.allSatisfy({ $0.visibleEntries(isActive: false).isEmpty }) {
                            Text("This chat has no messages.").foregroundStyle(.secondary)
                        }
                        TranscriptBottomSentinel()
                    }
                    .transcriptColumn(bottomPadding: 0)
                }
                .transcriptViewport($viewport, chat: chat.id, composerFocused: false)
                .accessibilityIdentifier("codex-archived-transcript")
            } else if let failure {
                ContentUnavailableView {
                    Label("Chat unavailable", systemImage: "archivebox")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { attempt += 1 }.buttonStyle(.borderedProminent)
                }
            } else {
                ChatHistorySkeleton()
            }
        }
        .background(ChatTheme.background)
        .navigationTitle(chat.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.accessibilityIdentifier("close-archived-codex-chat")
            }
        }
        .task(id: attempt) {
            failure = nil
            let client = endpoint.makeClient()
            do {
                let value = try await client.readArchivedChat(chat.id.chat)
                if !Task.isCancelled {
                    turns = value.turns
                    olderCursor = value.olderTurnsCursor
                    if let olderCursor { seenCursors.insert(olderCursor) }
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            await client.close()
        }
    }

    private func loadEarlierTurns() async {
        guard let cursor = olderCursor, !loadingEarlierTurns else { return }
        loadingEarlierTurns = true
        historyIssue = nil
        let client = endpoint.makeClient()
        defer { loadingEarlierTurns = false }
        do {
            let page = try await client.readArchivedChat(chat.id.chat, before: cursor)
            try Task.checkCancellation()
            if let next = page.olderTurnsCursor, !seenCursors.insert(next).inserted {
                olderCursor = nil
                throw CodexLiveError.invalidResponse
            }
            var existing = Set((turns ?? []).map(\.id))
            turns = page.turns.filter { existing.insert($0.id).inserted } + (turns ?? [])
            olderCursor = page.olderTurnsCursor
        } catch {
            if !Task.isCancelled { historyIssue = error.localizedDescription }
        }
        await client.close()
    }
}

struct CodexSavedChatScreen: View {
    let endpoint: CodexLocalEndpoint
    let initialChat: CodexChatSummary?
    let workspaceID: String
    var isMainChat = false
    var startLocation: CodexChatStartLocation?
    var initialApprovalPolicy: CodexInitialApprovalPolicy?
    var showSideChats: (() -> Void)? = nil
    @State private var session: CodexWorkspaceSession?
    @State private var draft = ""
    @State private var draftAttachments: [ChatAttachment] = []
    @State private var showVoiceSettings = false
    @State private var showFollowUpSettings = false
    @State private var showUsage = false
    @AppStorage(CodexFollowUpPreference.key) private var followUpPreference = CodexFollowUpPreference.steer
    @State private var workflowSheet: CodexWorkflowSheet?
    @State private var historyAnchor: String?
    @State private var showModelPicker = false
    @State private var composerHeight: CGFloat = 0
    @State private var viewport = TranscriptViewport()
    @State private var showsCompletedToolCalls = false
    @State private var composerFocused = false
    @State private var chatActions = CodexChatActions()
    @State private var linkedParent: WorkspaceVisit?
    @State private var linkedSelection: WorkspaceRoute?
    @State private var linkedReply: LinkedReplySource?
    @State private var linkedReplyDestination: WorkspaceChatID?
    @State private var promptEdit: CodexPromptEditTarget?
    @State private var highlightedCitation: AssistantCitation?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var citeErrorAlert: String?
    @Environment(WorkspaceState.self) private var workspace

    private var chat: CodexChatSummary? { session?.chat }
    private var savedTitle: String {
        chatKey.flatMap { workspace.codexChatTitle(for: $0) } ?? chat?.title ?? initialChat?.title ?? "New chat"
    }
    private var title: String { isMainChat ? "Main Chat" : savedTitle }
    private var turns: [CodexTranscriptTurn] { session?.turns ?? [] }
    private var activeTurnID: String? { session?.activeTurnID }
    private var hasCompletedToolCalls: Bool {
        turns.contains { $0.id != activeTurnID && !$0.progress.items.isEmpty }
    }
    private var approvals: [CodexChatApproval] { session?.approvals ?? [] }
    private var responding: Set<UUID> { session?.responding ?? [] }
    private var ready: Bool { session?.ready == true }
    private var working: Bool { session?.working == true }
    private var stopping: Bool { session?.stopping == true }
    private var sending: Bool { session?.sending == true }
    private var canSubmit: Bool { session?.canManageWorkflow == true && !managingChat }
    private var lastReportedUsage: ContextUsage? {
        let model = session?.configOptions.first { $0.category == .model }?.currentValue
        return chatKey.flatMap { workspace.lastReportedContext(for: $0, model: model) }
    }
    private var activeModelID: String? {
        session?.configOptions.first { $0.category == .model }?.currentValue
    }
    private var usageRoute: ChatUsageRoute? {
        guard let session, ready else { return nil }
        return ChatUsageRoute(
            executorName: "Codex",
            activeModelID: activeModelID,
            cachedSnapshot: session.subscriptionUsage,
            load: { try await session.loadSubscriptionUsage() }
        )
    }
    private var managingChat: Bool { chatKey.map { workspace.managingCodexChats.contains($0) } ?? false }
    private var composerSettings: ChatComposerSettings {
        .init(options: session?.configOptions ?? [], configuring: session?.configuring == true,
              working: working || sending || session?.workflowBusy == true, error: session?.configError) { [session] id, value in
            await session?.setConfigOption(id, value: value) ?? false
        }
    }
    private var progress: CodexTurnProgress { session?.progress ?? .init() }

    private var chatKey: WorkspaceChatID? {
        (chat ?? initialChat).map { .init(workspace: workspaceID, chat: $0.id) }
    }

    private var savedChatVisit: WorkspaceVisit? {
        guard let chatKey else { return nil }
        let summary = workspace.codexChatSummary(for: chatKey) ?? chat
        return WorkspaceVisit(id: chatKey, title: savedTitle, attachedTo: summary?.attachedToThreadID)
    }

    private func newChat() {
        workspace.open(.newCodexChat(in: workspaceID))
    }

    private var editor: Binding<String> {
        guard let chatKey else { return $draft }
        return Binding(get: { workspace.drafts[chatKey] }, set: { workspace.drafts[chatKey] = $0 })
    }

    private var attachments: Binding<[ChatAttachment]> {
        guard let chatKey else { return $draftAttachments }
        return Binding(
            get: { workspace.drafts[attachments: chatKey] },
            set: { workspace.drafts[attachments: chatKey] = $0 }
        )
    }

    private var composerTools: CodexComposerTools? {
        guard let session, let chatKey, let cwd = session.workingDirectory, !cwd.isEmpty else { return nil }
        return CodexComposerTools(selected: Binding(
            get: { workspace.drafts[codexTools: chatKey] },
            set: { workspace.drafts[codexTools: chatKey] = $0 }
        ), load: session.composerTools)
    }

    var body: some View {
        transcript
        .accessibilityHidden(showModelPicker && composerSettings.hasChoices)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if ready, let session {
                VStack(alignment: .leading, spacing: 0) {
                    CodexWorkflowIndicators(session: session) { showWorkflow(.goal) }
                    ComposerQueue(messages: session.queuedMessages, sendingID: session.sendingQueuedID,
                                  paused: session.queuePaused, canResume: !stopping,
                                  remove: session.removeQueuedMessage, resume: session.resumeQueue)
                    composer
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
            }
        }
        .modifier(ChatModelPicker(settings: composerSettings, composerHeight: composerHeight,
                                  chatID: chatKey?.chat, isExpanded: $showModelPicker))
        .moonpoolChat(agentID: workspaceID, working: working, visible: workspace.calls.presentation == nil)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                WorkspaceChatHeading(title: title, workspaceName: workspace.agent(workspaceID)?.name ?? "Codex")
                    .accessibilityIdentifier("chat-heading")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("New chat", systemImage: "square.and.pencil", action: newChat)
                        .disabled(chatKey == nil)
                    if let showSideChats {
                        SideChatsButton(action: showSideChats)
                    }
                    if let chatKey {
                        if ready, let visit = savedChatVisit {
                            let summary = workspace.codexChatSummary(for: chatKey) ?? chat
                            if summary?.canHaveAttachedChats == true {
                                Button("Linked chats", systemImage: "link") { linkedParent = visit }
                                    .accessibilityIdentifier("open-linked-codex-chats")
                            }
                            CodexChatActionButtons(chat: visit, actions: chatActions) {
                                if workspace.visibleChat == chatKey { workspace.open(workspaceID, chat: $0) }
                            }
                        }
                        if hasCompletedToolCalls {
                            ToolCallsMenuButton(showsCompletedCalls: $showsCompletedToolCalls)
                        }
                        FollowUpButton(chat: chatKey, title: title)
                    }
                    if let session, ready {
                        Button("Usage", systemImage: "gauge.with.dots.needle.67percent") {
                            showModelPicker = false
                            composerFocused = false
                            showUsage = true
                        }
                        .accessibilityIdentifier("chat-usage")
                        CodexWorkflowMenu(session: session, open: showWorkflow) {
                            viewport.jumpToLatest()
                            Task { await session.compactContext() }
                        }
                    }
                    Button("Call Codex directly", systemImage: "phone") {
                        workspace.calls.present(.codex(CodexVoiceCallModel(endpoint: endpoint, workspace: workspace,
                                                                          workspaceID: workspaceID)))
                    }
                    .disabled(!workspace.calls.canOpen())
                    .accessibilityIdentifier("call-codex-direct")
                    Button("Codex settings", systemImage: "gearshape") { showFollowUpSettings = true }
                        .accessibilityIdentifier("codex-follow-up-settings")
                    Button("Voice settings", systemImage: "waveform") { showVoiceSettings = true }
                        .accessibilityIdentifier("codex-voice-settings")
                    WorkspaceSearchButton()
                    Button("Open Inbox", systemImage: "tray") { workspace.showSidebar(.inbox) }
                } label: { Label("Chat actions", systemImage: "ellipsis.circle") }
                .accessibilityIdentifier("codex-chat-actions")
                Button("Call in this chat", systemImage: "phone") {
                    if workspace.calls.active?.chat == chatKey, workspace.calls.active != nil { workspace.calls.resume() }
                    else if let session {
                        workspace.calls.present(.codex(CodexVoiceCallModel(endpoint: endpoint, workspace: workspace,
                                                                         workspaceID: workspaceID, session: session)))
                    }
                }
                    .labelStyle(.iconOnly)
                    .disabled(!ready || chat == nil || !workspace.calls.canOpen(chat: chatKey))
                    .accessibilityIdentifier("call-codex-in-chat")
            }
        }
        .sheet(isPresented: $showFollowUpSettings) { CodexFollowUpSettings() }
        .sheet(isPresented: $showUsage) {
            if let usageRoute {
                SubscriptionUsageSheet(route: usageRoute, context: session?.context ?? lastReportedUsage,
                                       contextIsLastReported: session?.context == nil)
            }
        }
        .sheet(isPresented: $showVoiceSettings) {
            AgentVoiceSettings(workspaceID: workspaceID, availableVoices: { try await endpoint.subscriptionVoices() })
        }
        .sheet(item: $linkedParent, onDismiss: {
            if let selection = linkedSelection, workspace.path.last?.workspace == selection.workspace {
                workspace.open(selection)
            }
            linkedSelection = nil
        }) { parent in
            if let agent = workspace.agent(workspaceID) {
                ChatPicker(agent: agent, attachedTo: parent) { route in
                    linkedSelection = route
                    linkedParent = nil
                }
            }
        }
        .sheet(item: $linkedReply, onDismiss: {
            if let destination = linkedReplyDestination, workspace.visibleChat == chatKey {
                workspace.open(destination.workspace, chat: destination.chat)
            }
            linkedReplyDestination = nil
        }) { source in
            LinkedReplySheet(source: source) { quote in
                linkedReplyDestination = try await openLinkedReply(to: source.parent, quote: quote)
                linkedReply = nil
            }
        }
        .modifier(CodexChatActionPrompts(actions: chatActions))
        .task { await workspace.refreshCodexPins(for: workspaceID) }
        .sheet(item: $promptEdit) { target in
            CodexPromptEditSheet(text: target.text) { text in
                guard let session else { throw CodexLiveError.connectionClosed }
                try session.addPromptRevision(target, text: text)
                promptEdit = nil
            }
        }
        .sheet(item: $workflowSheet) { sheet in
            if let session {
                switch sheet {
                case .status:
                    CodexChatStatusSheet(session: session, workspacePath: session.workingDirectory ?? endpoint.workspace,
                                         lastReportedUsage: lastReportedUsage)
                case .goal:
                    CodexChatGoalSheet(session: session)
                case .review:
                    CodexChatReviewSheet(session: session) { viewport.jumpToLatest() }
                }
            }
        }
        .task {
            let active = session ?? workspace.codexSession(endpoint: endpoint, initialChat: initialChat, workspaceID: workspaceID,
                                                           isMainChat: isMainChat, startLocation: startLocation,
                                                           initialApprovalPolicy: initialApprovalPolicy)
            session = active
            workspace.retain(active)
            active.showSavedHistory()
            visitIfReady()
        }
        .onChange(of: ready) { visitIfReady() }
        .onChange(of: chat?.id) { visitIfReady() }
        .onChange(of: activeTurnID) { showsCompletedToolCalls = false }
        .onChange(of: workspace.pendingCitationJump) { consumePendingCitationJumpIfNeeded() }
        .alert("Could not add quote", isPresented: Binding(
            get: { citeErrorAlert != nil },
            set: { if !$0 { citeErrorAlert = nil } }
        )) {
            Button("OK", role: .cancel) { citeErrorAlert = nil }
        } message: {
            Text(citeErrorAlert ?? "")
        }
        .onDisappear {
            highlightClearTask?.cancel()
            highlightClearTask = nil
            session?.hideSavedHistory()
            if let chatKey { workspace.leave(chatKey) }
        }
    }

    private func visitIfReady() {
        guard ready, let chatKey else { return }
        workspace.visit(chatKey, title: title)
        consumePendingCitationJumpIfNeeded()
    }

    private func citeAssistantText(_ citation: AssistantCitation) {
        let updated = AssistantCitation.appending(citation, to: editor.wrappedValue)
        guard AssistantCitation.draftWithinLimit(updated) else {
            citeErrorAlert = "This quote would make the message too long to send. Shorten the draft or select less text."
            return
        }
        editor.wrappedValue = updated
        composerFocused = true
    }

    private func openCitationSource(_ citation: AssistantCitation) {
        if let chatKey, citation.environmentId == chatKey.workspace && citation.threadId == chatKey.chat {
            jumpAndHighlightCitation(citation)
        } else {
            workspace.pendingCitationJump = citation
            workspace.open(citation.environmentId, chat: citation.threadId)
        }
    }

    private func consumePendingCitationJumpIfNeeded() {
        guard ready, let chatKey,
              let pending = workspace.pendingCitationJump,
              pending.environmentId == chatKey.workspace,
              pending.threadId == chatKey.chat else { return }
        workspace.pendingCitationJump = nil
        jumpAndHighlightCitation(pending)
    }

    private func jumpAndHighlightCitation(_ citation: AssistantCitation) {
        composerFocused = false
        showModelPicker = false
        viewport.jumpToMessage("citation-msg-\(citation.messageId)")
        highlightedCitation = citation
        highlightClearTask?.cancel()
        highlightClearTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            if highlightedCitation == citation {
                highlightedCitation = nil
            }
        }
    }

    private func showWorkflow(_ sheet: CodexWorkflowSheet) {
        composerFocused = false
        showModelPicker = false
        session?.dismissWorkflowIssue()
        workflowSheet = sheet
    }

    private func openLinkedReply(to parent: WorkspaceChatID, quote: String) async throws -> WorkspaceChatID {
        guard workspace.visibleChat == parent,
              let linked = try await workspace.performCodexChatAction(.link, chat: parent) else {
            throw CodexLiveError.rejected("Open the original chat and try again.")
        }
        let destination = WorkspaceChatID(workspace: parent.workspace, chat: linked.id)
        let quotedText = quote.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }.joined(separator: "\n")
        let existing = workspace.drafts[destination]
        workspace.drafts[destination] = existing.isEmpty ? quotedText + "\n\n" : existing + "\n\n" + quotedText
        return destination
    }

    private var transcript: some View {
        let latestUserMessage = turns.latestUserMessageLocation(activeTurnID: activeTurnID)
        let activeTurn = turns.last { $0.id == activeTurnID }
        let firstActiveOutput = activeTurn?.entries.first { entry in
            if case .message(let message) = entry { return message.role != .user }
            return true
        }
        let startedAt = session?.activeTurnStartedAt
        let calls = workspace.calls.records(in: chatKey)
        let turnIDs = Set(turns.map(\.id))
        return ScrollViewReader { proxy in
            transcriptScroll(latestUserMessage: latestUserMessage, activeTurn: activeTurn,
                             firstActiveOutput: firstActiveOutput, startedAt: startedAt, calls: calls, turnIDs: turnIDs)
                .onChange(of: turns.first?.id) {
                    if let historyAnchor {
                        proxy.scrollTo(HistoryAnchor(turn: historyAnchor), anchor: .top)
                        self.historyAnchor = nil
                    }
                }
        }
    }

    private struct HistoryAnchor: Hashable { let turn: String }

    private func transcriptScroll(latestUserMessage: (turnID: String, messageID: String)?,
                                  activeTurn: CodexTranscriptTurn?, firstActiveOutput: CodexTranscriptEntry?,
                                  startedAt: Date?, calls: [ChatCallRecord], turnIDs: Set<String>) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let session, session.hasOlderTurns, ready || session.isReadOnly && session.client != nil {
                    olderTurnsButton(session)
                }
                if let session, session.historyDetailsFailed {
                    Button("Retry Loading Chat Details", systemImage: "arrow.clockwise") {
                        session.loadHistoryDetails()
                    }
                    .buttonStyle(.bordered)
                }
                ForEach(calls.filter {
                    if case .codexMessage(let id, _) = $0.anchor { return id.map { !turnIDs.contains($0) } ?? true }
                    return false
                }) { ChatCallReceipt(record: $0) }
                let actionCardResolutions = ActionCardResolution.resolve(
                    messages: turns.flatMap(\.messages).filter { $0.role == .user }.map { (nil, $0.text) }
                )
                let onActionCardSubmit: ((ActionCardSubmission) -> Void)? = session.flatMap { activeSession in
                    guard ready, activeSession.canManageWorkflow else { return nil }
                    return { submission in
                        let prompt = submission.formattedPrompt()
                        if working {
                            if workspace.alwaysSteer, let activeTurnID = activeSession.activeTurnID, !activeSession.queuesDuringTurn {
                                Task { _ = await activeSession.send(prompt, expectedSteeringTurnID: activeTurnID) }
                            } else {
                                activeSession.enqueue(prompt)
                            }
                        } else {
                            Task { _ = await activeSession.send(prompt) }
                        }
                    }
                }
                ForEach(turns) { turn in
                    turnRows(turn, latestUserMessage: latestUserMessage, firstActiveOutput: firstActiveOutput?.id,
                             startedAt: startedAt, calls: calls,
                             actionCardResolutions: actionCardResolutions,
                             onActionCardSubmit: onActionCardSubmit)
                }
                if workspace.calls.saveFailure == chatKey, chatKey != nil {
                    Text("This call couldn’t be saved on this device.").font(.footnote).foregroundStyle(.secondary)
                }
                if firstActiveOutput == nil, let startedAt {
                    WorkingTurnHeader(startedAt: startedAt)
                }
                ForEach(approvals) { approval in
                    if let questions = approval.questions {
                        CodexInputCard(questions: questions, responding: responding.contains(approval.id)) { values in
                            session?.answerInput(approval, values: values)
                        }
                    } else {
                        approvalCard(approval)
                    }
                }
                if let issue = session?.issue {
                    Text(issue).font(.footnote).foregroundStyle(.secondary)
                    if !ready, session?.requiresOpeningCreatedChat != true { Button("Reconnect") { session?.reconnect() } }
                } else if session?.isReadOnly == true {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("This chat is open for editing in another Codex session.", systemImage: "eye")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Try connecting for editing") { session?.reconnect() }
                    }
                    .accessibilityIdentifier("codex-chat-read-only")
                } else if !ready {
                    if turns.isEmpty {
                        ChatHistorySkeleton()
                            .frame(minHeight: 420)
                    } else {
                        ProgressView("Connecting to Codex…")
                    }
                } else if calls.isEmpty && turns.allSatisfy({ $0.visibleEntries(isActive: false).isEmpty }) && !working {
                    Text("Start a conversation").foregroundStyle(.secondary)
                }
                if let sendIssue = session?.sendIssue {
                    Text(sendIssue).font(.footnote).foregroundStyle(.secondary)
                }
                if let workflowIssue = session?.workflowIssue, workflowSheet == nil {
                    Text(workflowIssue).font(.footnote).foregroundStyle(.secondary)
                }
                if !progress.plan.isEmpty { TurnPlanCard(steps: progress.plan) }
                if let activeTurnID, activeTurn?.isCompactingContext != true {
                    let current = progress.items.last {
                        $0.state == .running && $0.kind != .summary && $0.kind != .planning
                    }
                    LiveTurnActivity(currentTool: current?.title, hasActivity: !progress.items.isEmpty) {
                        CodexActivityList(items: progress.items)
                    }
                    .id(activeTurnID)
                }
                TranscriptBottomSentinel()
            }
            .transcriptColumn(bottomPadding: 0)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("codex-saved-transcript")
        .transcriptViewport($viewport, chat: ready ? chatKey : nil, composerFocused: composerFocused)
    }

    @ViewBuilder
    private func turnRows(_ turn: CodexTranscriptTurn, latestUserMessage: (turnID: String, messageID: String)?,
                          firstActiveOutput: CodexTranscriptEntry.ID?, startedAt: Date?, calls: [ChatCallRecord],
                          actionCardResolutions: [String: ActionCardResolution],
                          onActionCardSubmit: ((ActionCardSubmission) -> Void)?) -> some View {
        let visibleEntries = turn.visibleEntries(isActive: turn.id == activeTurnID)
        let visibleIDs = Set(visibleEntries.map(\.id))
        let turnCalls = calls.filter {
            if case .codexMessage(let id, _) = $0.anchor { return id == turn.id }
            return false
        }
        let showsToolCalls = showsCompletedToolCalls && turn.id != activeTurnID && !turn.progress.items.isEmpty
        let hasChanges = turn.turnDiff.map { !$0.isEmpty } ?? !turn.fileChanges.isEmpty
        if !visibleEntries.isEmpty || showsToolCalls || !turnCalls.isEmpty || hasChanges {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(visibleEntries) { entry in
                    if turn.id == activeTurnID, entry.id == firstActiveOutput, let startedAt {
                        WorkingTurnHeader(startedAt: startedAt)
                    }
                    switch entry {
                    case .message(let message):
                        let showsReceipt = turn.id == latestUserMessage?.turnID &&
                            message.id == latestUserMessage?.messageID
                        let linkedReplyAction: (() -> Void)? = {
                            guard ready, let chatKey, chat?.canHaveAttachedChats == true,
                                  message.role != .user, !message.streaming, !message.text.isEmpty else {
                                return nil
                            }
                            return {
                                linkedReply = LinkedReplySource(parent: chatKey, id: message.id, text: message.text)
                            }
                        }()
                        CodexTranscriptMessage(
                            message: message,
                            receipt: showsReceipt ? message.receipt : nil,
                            photoClient: session?.client,
                            actionCardResolutions: actionCardResolutions,
                            onActionCardSubmit: onActionCardSubmit,
                            citationSource: chatKey.map {
                                AssistantCitationSource(environmentId: $0.workspace, threadId: $0.chat, messageId: message.id)
                            },
                            onCite: canSubmit ? { citeAssistantText($0) } : nil,
                            highlightedCitation: highlightedCitation,
                            onOpenCitationSource: { openCitationSource($0) },
                            onLinkedReply: linkedReplyAction,
                            linkedReplyIdentifier: linkedReplyAction == nil ? nil : "codex-ask-in-linked-chat-\(message.id)"
                        )
                        .id("citation-msg-\(message.id)")
                        if showsReceipt, let target = session?.editableLatestPrompt,
                           target.turnID == turn.id, target.messageID == message.id {
                            Button("Revise as follow-up", systemImage: "pencil") { promptEdit = target }
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .accessibilityIdentifier("codex-edit-latest-prompt")
                        }
                        ForEach(turnCalls.filter { $0.anchor == .codexMessage(turn: turn.id, after: message.id) }) {
                            ChatCallReceipt(record: $0)
                        }
                    case .contextCompaction(let compaction):
                        ContextCompactionLine(compaction: compaction)
                    case .artifact(let artifact):
                        CodexTranscriptArtifact(artifact: artifact)
                    }
                }
                if showsToolCalls {
                    CodexActivityList(items: turn.progress.items)
                        .padding(12)
                        .contentPanel()
                }
                if let chatKey, hasChanges { reviewChanges(in: turn, chat: chatKey) }
                ForEach(turnCalls.filter {
                    if case .codexMessage(_, let id) = $0.anchor { return id.map { !visibleIDs.contains(.message($0)) } ?? true }
                    return false
                }) { ChatCallReceipt(record: $0) }
            }
            .id(HistoryAnchor(turn: turn.id))
        }
    }

    @ViewBuilder
    private func reviewChanges(in turn: CodexTranscriptTurn, chat: WorkspaceChatID) -> some View {
        let attach: ([CodeReviewDiff.Comment]) -> Void = { comments in
            workspace.drafts[chat] = CodeReviewDiff.Comment.append(comments, to: workspace.drafts[chat])
        }
        let readSource: (CodeReviewDiff.File) async throws -> CodeReviewSource = { file in
            guard let session, session.locator == chat, let client = session.client else {
                throw CodexLiveError.connectionClosed
            }
            return try await client.readChangedFile(file, in: chat.chat)
        }
        let attachSource: (CodeReviewSource) -> Void = { source in
            workspace.drafts[chat] = source.appendingReference(to: workspace.drafts[chat])
        }
        if let diff = turn.turnDiff {
            if !diff.isEmpty {
                CodeReviewButton(source: .turn(diff), attach: attach, readSource: readSource, attachSource: attachSource)
            }
        } else {
            ForEach(Array(turn.fileChanges.enumerated()), id: \.element.id) { index, change in
                CodeReviewButton(source: .fileChange(change),
                                 title: turn.fileChanges.count == 1 ? "Review changes" : "Review patch \(index + 1)",
                                 attach: attach, readSource: readSource, attachSource: attachSource)
            }
        }
    }

    private func olderTurnsButton(_ session: CodexWorkspaceSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.loadingOlderTurns {
                ChatHistorySkeleton(compact: true)
            } else {
                Button {
                    let previous = turns.first?.id
                    historyAnchor = turns.first {
                        !$0.visibleEntries(isActive: $0.id == activeTurnID).isEmpty
                            || (showsCompletedToolCalls && !$0.progress.items.isEmpty)
                    }?.id
                    viewport.follow = TranscriptFollow(following: false)
                    Task {
                        await session.loadOlderTurns()
                        if turns.first?.id == previous { historyAnchor = nil }
                    }
                } label: {
                    Label("Load Earlier Turns", systemImage: "arrow.up.clockwise")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("codex-load-older-turns")
            }
            if let issue = session.historyIssue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        let delivery = followUpPreference.delivery(activeTurnID: activeTurnID,
                                                   queueOnly: session?.queuesDuringTurn == true,
                                                   alwaysSteer: workspace.alwaysSteer)
        let submission = delivery.primary.submission
        return ChatComposer(
            prompt: submission == .queue ? "Queue a follow-up" : working ? "Follow up" : "Message Codex",
            chatID: chatKey?.chat, fieldID: "codex-composer",
            sendID: submission == .queue ? "codex-queue-send" : working ? "codex-steer-send" : "send-message",
            stopID: "stop-codex-turn", stopTitle: "Stop turn", draft: editor, attachments: attachments,
            modelPickerVisible: $showModelPicker, editorFocus: $composerFocused,
            settings: composerSettings, context: session?.context, contextChat: chatKey,
            usageRoute: usageRoute,
            onOpenUsage: usageRoute == nil ? nil : {
                showModelPicker = false
                composerFocused = false
                showUsage = true
            },
            canDictate: canSubmit, canSubmit: canSubmit,
            transcribe: DictationFixture.transcribe ?? endpoint.dictation.transcribe,
            submission: submission, stopping: stopping,
            stop: working ? { Task { await session?.interrupt() } } : nil,
            followUpAlternative: delivery.alternate.map { alternate in
                .init(submission: alternate.submission, action: { submitDraft(alternate) })
            },
            identifiesDictationSubmission: true, codexTools: composerTools,
            onOpenCitationSource: { openCitationSource($0) },
            submit: { submitDraft(delivery.primary) }
        )
    }

    private func approvalCard(_ approval: CodexChatApproval) -> some View {
        let owningSession = session
        return CodexApprovalCard(approval: approval, responding: responding.contains(approval.id),
                                 authenticationIssue: owningSession?.approvalAuthenticationIssues[approval.id]) {
            owningSession?.answer($0, decision: $1)
        }
    }

    private func submitDraft(_ delivery: CodexPromptDelivery) {
        guard let session, canSubmit else { return }
        let message = ComposerDraft(text: editor, files: attachments, tools: composerTools?.$selected)
        guard message.hasContent else { return }
        composerFocused = false
        viewport.jumpToLatest()
        if case .queue = delivery {
            session.enqueue(message.text, attachments: message.attachments, tools: message.tools)
            message.clear()
        } else if case .steerUnavailable = delivery {
            session.reportSteeringUnavailable("This turn can’t be steered right now.")
        } else {
            Task {
                if await session.send(message.text, attachments: message.attachments, tools: message.tools,
                                      expectedSteeringTurnID: delivery.steeringTurnID) != nil { message.clear() }
            }
        }
    }

}

private struct CodexTranscriptMessage: View {
    let message: CodexChatMessage
    var receipt: MessageReceipt?
    var photoClient: CodexLiveClient?
    var actionCardResolutions: [String: ActionCardResolution] = [:]
    var onActionCardSubmit: ((ActionCardSubmission) -> Void)?
    var citationSource: AssistantCitationSource? = nil
    var onCite: ((AssistantCitation) -> Void)? = nil
    var highlightedCitation: AssistantCitation? = nil
    var onOpenCitationSource: ((AssistantCitation) -> Void)? = nil
    var onLinkedReply: (() -> Void)? = nil
    var linkedReplyIdentifier: String? = nil

    var body: some View {
        if message.role == .user {
            if let invocation = CronInvocation.parse(message.text) {
                ChatCronInvocationView(
                    invocation: invocation,
                    photos: message.photos,
                    photoClient: photoClient
                )
            } else {
                TranscriptUserMessage(
                    text: message.text,
                    photos: message.photos,
                    receipt: receipt,
                    photoClient: photoClient,
                    onOpenCitationSource: onOpenCitationSource
                )
            }
        } else if !message.text.isEmpty || !message.photos.isEmpty {
            TranscriptAssistantMessage(
                text: message.text,
                photos: message.photos,
                streaming: message.streaming,
                photoClient: photoClient,
                actionCardResolutions: actionCardResolutions,
                onActionCardSubmit: onActionCardSubmit,
                demoMediaLoader: photoClient.map { client in { id in try await client.readDemoMedia(id) } },
                citationSource: citationSource,
                onCite: onCite,
                highlightedCitation: highlightedCitation,
                onLinkedReply: onLinkedReply,
                linkedReplyIdentifier: linkedReplyIdentifier
            )
        }
    }
}

private struct CodexInputCard: View {
    let questions: [CodexInputQuestion]
    let responding: Bool
    let submit: ([String: String]) -> Void
    @State private var choices: [String: String] = [:]
    @State private var custom: [String: String] = [:]

    private var answers: [String: String] {
        Dictionary(uniqueKeysWithValues: questions.compactMap {
            let text = choices[$0.id] ?? custom[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let text, !text.isEmpty else { return nil }
            return ($0.id, text)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Codex needs your input", systemImage: "text.bubble")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.warning)
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 8) {
                    if !question.header.isEmpty { Text(question.header).font(.caption.weight(.semibold)).foregroundStyle(ChatTheme.muted) }
                    Text(question.prompt).font(.subheadline)
                    ForEach(question.options) { option in
                        Button {
                            choices[question.id] = option.label
                            custom[question.id] = nil
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.label).font(.subheadline.weight(.semibold))
                                    if !option.detail.isEmpty { Text(option.detail).font(.caption).foregroundStyle(ChatTheme.muted) }
                                }
                                Spacer()
                                Image(systemName: choices[question.id] == option.label ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(ChatTheme.accent)
                                    .accessibilityHidden(true)
                            }
                            .padding(10)
                            .frame(minHeight: 44)
                            .background(ChatTheme.raised, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(choices[question.id] == option.label ? .isSelected : [])
                    }
                    if question.acceptsFreeText {
                        TextField(question.options.isEmpty ? "Your answer" : "Other answer", text: Binding(
                            get: { custom[question.id, default: ""] },
                            set: { custom[question.id] = String($0.prefix(1_000)); choices[question.id] = nil }
                        ), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                    }
                }
            }
            Button(responding ? "Sending…" : "Submit answers") { submit(answers) }
                .buttonStyle(.borderedProminent)
                .disabled(answers.count != questions.count || responding)
        }
        .disabled(responding)
        .padding(14)
        .contentPanel()
    }
}

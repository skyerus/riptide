import RiptideCore
import SwiftUI

struct CodexLiveScreen: View {
    let endpoint: CodexLocalEndpoint
    let showSavedChats: () -> Void
    @Environment(WorkspaceState.self) private var workspace
    @State private var session: CodexWorkspaceSession?
    @State private var turn: CodexLiveTurn?
    @State private var watchedTurnStartedAt: Date?
    @State private var status = "Joining the running turn…"
    @State private var active = false
    @State private var failure: String?
    @State private var attempt = 0
    @State private var draft = ""
    @State private var attachments: [ChatAttachment] = []
    @State private var receipt: String?
    @State private var output = ""
    @State private var outputEvents = 0
    @State private var replies = CodexTranscriptTurn(id: "")
    @State private var patch: String?
    @State private var context: ContextUsage?
    @State private var viewport = TranscriptViewport()
    @State private var editorFocused = false
    @State private var showFollowUpSettings = false
    @State private var showUsage = false
    @State private var highlightedCitation: AssistantCitation?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var citeErrorAlert: String?
    @AppStorage(CodexFollowUpPreference.key) private var followUpPreference = CodexFollowUpPreference.steer

    private var workingSince: Date? {
        if active { return watchedTurnStartedAt }
        guard session?.activeTurnID != turn?.turnID else { return nil }
        return session?.activeTurnStartedAt
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(status).font(.headline)
                            .foregroundStyle(active ? ChatTheme.accent : Color.primary)
                            .accessibilityIdentifier("codex-turn-status")
                        if let turn {
                            Text("\(turn.model ?? "Codex") · Turn \(turn.turnID.suffix(8))")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("codex-turn-id")
                        }
                    }
                    if let prompt = turn?.prompt {
                        Text(prompt)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let workingSince {
                        WorkingTurnHeader(startedAt: workingSince)
                    }
                    if outputEvents > 0 {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Live output · \(outputEvents) updates")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("codex-live-updates")
                            Text(output.trimmingCharacters(in: .newlines))
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("codex-live-output")
                        }
                        .padding(12)
                        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                    }
                    let actionCardResolutions = ActionCardResolution.resolve(
                        messages: (session?.turns ?? [])
                            .flatMap(\.messages)
                            .filter { $0.role == .user }
                            .map { (nil, $0.text) }
                    )
                    let onActionCardSubmit: ((ActionCardSubmission) -> Void)? = session.flatMap { activeSession in
                        guard activeSession.ready, activeSession.canManageWorkflow else { return nil }
                        return { submission in
                            let prompt = submission.formattedPrompt()
                            if active || activeSession.working {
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
                    let demoLoader = demoMediaLoader(for: session?.client)
                    ForEach(replies.visibleEntries(isActive: active)) { entry in
                        switch entry {
                        case .message(let reply):
                            TranscriptAssistantMessage(
                                text: reply.text,
                                photos: reply.photos,
                                streaming: active && reply.streaming,
                                photoClient: session?.client,
                                actionCardResolutions: actionCardResolutions,
                                onActionCardSubmit: onActionCardSubmit,
                                demoMediaLoader: demoLoader,
                                citationSource: turn.map {
                                    AssistantCitationSource(
                                        environmentId: session?.locator?.workspace ?? WorkspaceState.localID,
                                        threadId: $0.threadID,
                                        messageId: reply.id
                                    )
                                },
                                onCite: session?.canManageWorkflow == true ? { citeAssistantText($0) } : nil,
                                highlightedCitation: highlightedCitation
                            )
                                .id("citation-msg-\(reply.id)")
                                .accessibilityIdentifier("codex-assistant-reply")
                        case .contextCompaction(let compaction):
                            ContextCompactionLine(compaction: compaction)
                        case .artifact(let artifact):
                            CodexTranscriptArtifact(artifact: artifact)
                        }
                    }
                    if let turn, let session {
                        let followUps = session.turns.drop(while: { $0.id != turn.turnID })
                        let latestUserMessage = followUps.latestUserMessageLocation(activeTurnID: session.activeTurnID)
                        ForEach(followUps) { followUp in
                            let firstUserID = followUp.messages.first { $0.role == .user }?.id
                            ForEach(followUp.visibleEntries(isActive: followUp.id == session.activeTurnID)) { entry in
                                switch entry {
                                case .message(let message):
                                    if message.role == .user {
                                        if followUp.id != turn.turnID || message.id != firstUserID {
                                            if let invocation = CronInvocation.parse(message.text) {
                                                ChatCronInvocationView(
                                                    invocation: invocation,
                                                    photos: message.photos,
                                                    photoClient: session.client
                                                )
                                            } else {
                                                let showsReceipt = followUp.id == latestUserMessage?.turnID &&
                                                    message.id == latestUserMessage?.messageID
                                                TranscriptUserMessage(text: message.text, photos: message.photos,
                                                                      receipt: showsReceipt ? message.receipt : nil,
                                                                      photoClient: session.client,
                                                                      onOpenCitationSource: { openCitationSource($0) })
                                            }
                                        }
                                    } else if followUp.id != turn.turnID {
                                        TranscriptAssistantMessage(
                                            text: message.text,
                                            photos: message.photos,
                                            streaming: message.streaming,
                                            photoClient: session.client,
                                            actionCardResolutions: actionCardResolutions,
                                            onActionCardSubmit: onActionCardSubmit,
                                            demoMediaLoader: demoLoader,
                                            citationSource: AssistantCitationSource(
                                                environmentId: session.locator?.workspace ?? WorkspaceState.localID,
                                                threadId: turn.threadID,
                                                messageId: message.id
                                            ),
                                            onCite: session.canManageWorkflow ? { citeAssistantText($0) } : nil,
                                            highlightedCitation: highlightedCitation
                                        )
                                        .id("citation-msg-\(message.id)")
                                    }
                                case .contextCompaction(let compaction):
                                    if followUp.id != turn.turnID {
                                        ContextCompactionLine(compaction: compaction)
                                    }
                                case .artifact(let artifact):
                                    CodexTranscriptArtifact(artifact: artifact)
                                }
                            }
                        }
                    }
                    if let patch, !patch.isEmpty {
                        CodeReviewButton(
                            source: .turn(patch), attach: { draft = CodeReviewDiff.Comment.append($0, to: draft) },
                            readSource: { file in
                                guard let client = session?.client, let turn else { throw CodexLiveError.connectionClosed }
                                return try await client.readChangedFile(file, in: turn.threadID)
                            },
                            attachSource: { draft = $0.appendingReference(to: draft) }
                        )
                    }
                    if let receipt {
                        Text(receipt).font(.footnote).foregroundStyle(ChatTheme.accent)
                            .accessibilityIdentifier("codex-steer-receipt")
                    }
                    if let failure {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                        if !active {
                            Button("Join running turn") { attempt += 1 }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("codex-reconnect")
                        }
                    }
                    if let issue = session?.sendIssue ?? session?.issue {
                        Text(issue).font(.footnote).foregroundStyle(.secondary)
                    }
                    TranscriptBottomSentinel()
                }
                .transcriptColumn(bottomPadding: 0)
            }
            .scrollDismissesKeyboard(.interactively)
            .transcriptViewport($viewport, composerFocused: editorFocused)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let session, session.ready {
                    VStack(alignment: .leading, spacing: 0) {
                        ComposerQueue(messages: session.queuedMessages, sendingID: session.sendingQueuedID,
                                      paused: session.queuePaused, canResume: !session.stopping,
                                      remove: session.removeQueuedMessage, resume: session.resumeQueue)
                        composer(session)
                    }
                }
            }
        }
        .moonpoolChat(agentID: session?.locator?.workspace ?? "codex", working: active, visible: workspace.calls.presentation == nil)
        .navigationTitle("Live Codex")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if session?.ready == true {
                    Button("Usage", systemImage: "gauge.with.dots.needle.67percent") {
                        editorFocused = false
                        showUsage = true
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("chat-usage")
                }
                Button("Codex settings", systemImage: "gearshape") { showFollowUpSettings = true }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("codex-follow-up-settings")
                Button("Saved chats", systemImage: "bubble.left.and.bubble.right", action: showSavedChats)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("saved-codex-chats")
                Button("Call Codex", systemImage: "phone") {
                    workspace.calls.present(.codex(CodexVoiceCallModel(endpoint: endpoint, workspace: workspace,
                                                                     workspaceID: WorkspaceState.localID)))
                }
                    .disabled(!workspace.calls.canOpen())
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("call-codex")
            }
        }
        .sheet(isPresented: $showFollowUpSettings) { CodexFollowUpSettings() }
        .sheet(isPresented: $showUsage) {
            if let session, session.ready {
                SubscriptionUsageSheet(
                    route: ChatUsageRoute(
                        executorName: "Codex",
                        activeModelID: session.configOptions.first { $0.category == .model }?.currentValue ?? turn?.model,
                        cachedSnapshot: session.subscriptionUsage,
                        load: { try await session.loadSubscriptionUsage() }
                    ),
                    context: session.context ?? context,
                    contextIsLastReported: false
                )
            }
        }
        .task(id: attempt) { await watch() }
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
        }
    }

    private func citeAssistantText(_ citation: AssistantCitation) {
        let updated = AssistantCitation.appending(citation, to: draft)
        guard AssistantCitation.draftWithinLimit(updated) else {
            citeErrorAlert = "This quote would make the message too long to send. Shorten the draft or select less text."
            return
        }
        draft = updated
        editorFocused = true
    }

    private func openCitationSource(_ citation: AssistantCitation) {
        if citation.threadId == turn?.threadID {
            editorFocused = false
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
        } else {
            workspace.pendingCitationJump = citation
            workspace.open(citation.environmentId, chat: citation.threadId)
        }
    }

    private func demoMediaLoader(for client: CodexLiveClient?) -> (@Sendable (UUID) async throws -> DemoAssetPayload)? {
        guard let client else { return nil }
        return { id in try await client.readDemoMedia(id) }
    }

    private func composerTools(_ session: CodexWorkspaceSession) -> CodexComposerTools? {
        guard let chatKey = session.locator, let cwd = session.workingDirectory, !cwd.isEmpty else { return nil }
        return CodexComposerTools(selected: Binding(
            get: { workspace.drafts[codexTools: chatKey] },
            set: { workspace.drafts[codexTools: chatKey] = $0 }
        ), load: session.composerTools)
    }

    private func composer(_ session: CodexWorkspaceSession) -> some View {
        let canSubmit = session.canManageWorkflow
        let delivery = followUpPreference.delivery(activeTurnID: session.activeTurnID,
                                                   queueOnly: session.queuesDuringTurn,
                                                   alwaysSteer: workspace.alwaysSteer)
        let submission = delivery.primary.submission
        return ChatComposer(
            prompt: submission == .queue ? "Queue a follow-up" : session.working ? "Follow up" : "Message Codex",
            chatID: turn?.threadID, fieldID: "codex-steer-input",
            sendID: submission == .queue ? "codex-queue-send" : "codex-steer-send", draft: $draft, attachments: $attachments,
            modelPickerVisible: .constant(false), editorFocus: $editorFocused, context: session.context ?? context,
            usageRoute: ChatUsageRoute(
                executorName: "Codex",
                activeModelID: session.configOptions.first { $0.category == .model }?.currentValue ?? turn?.model,
                cachedSnapshot: session.subscriptionUsage,
                load: { try await session.loadSubscriptionUsage() }
            ),
            onOpenUsage: {
                editorFocused = false
                showUsage = true
            },
            canDictate: canSubmit, canSubmit: canSubmit,
            transcribe: DictationFixture.transcribe ?? endpoint.dictation.transcribe,
            submission: submission,
            followUpAlternative: delivery.alternate.map { alternate in
                .init(submission: alternate.submission, action: { submitDraft(alternate) })
            },
            identifiesDictationSubmission: true, codexTools: composerTools(session),
            onOpenCitationSource: { openCitationSource($0) },
            submit: { submitDraft(delivery.primary) }
        )
    }

    private func watch() async {
        viewport.jumpToLatest()
        let peer = endpoint.makeClient()
        session = nil
        turn = nil
        watchedTurnStartedAt = nil
        active = false
        status = "Joining the running turn…"
        failure = nil
        receipt = nil
        output = ""
        outputEvents = 0
        replies = CodexTranscriptTurn(id: "")
        patch = nil
        context = nil
        do {
            let joined = try await peer.attach()
            turn = joined
            let now = Date.now
            watchedTurnStartedAt = min(joined.startedAt ?? now, now)
            for compaction in joined.compactions { replies.upsert(compaction) }
            let saved = workspace.codexSession(endpoint: endpoint,
                                               initialChat: .init(id: joined.threadID, title: "Codex on this Mac"),
                                               workspaceID: WorkspaceState.localID)
            session = saved
            saved.start()
            active = true
            status = "Watching a turn already in progress"
            for try await event in peer.events {
                switch event {
                case .output(_, let text):
                    output = String((output + text).suffix(3_000))
                    outputEvents += 1
                case .assistantDelta(_, let itemID, let text):
                    replies.appendReply(text, id: itemID)
                case .assistantCompleted(_, let message):
                    replies.upsert(message)
                case .contextCompaction(_, let compaction):
                    replies.upsert(compaction)
                case .diff(_, let update):
                    patch = update
                case .context(_, let usage):
                    context = usage
                case .completed(_, let outcome):
                    context = nil
                    status = outcome == "completed" ? "Turn completed" : "Turn \(outcome)"
                    active = false
                    await peer.close()
                    return
                }
            }
        } catch {
            if !Task.isCancelled {
                status = (error as? CodexLiveError) == .noActiveTurn
                    ? "No active chat turn" : (turn == nil ? "Couldn’t join a turn" : "Connection closed")
                failure = error.localizedDescription
            }
        }
        active = false
        await peer.close()
    }

    private func submitDraft(_ delivery: CodexPromptDelivery) {
        guard let session, session.canManageWorkflow else { return }
        let message = ComposerDraft(text: $draft, files: $attachments, tools: composerTools(session)?.$selected)
        guard message.hasContent else { return }
        editorFocused = false
        if case .queue = delivery {
            session.enqueue(message.text, attachments: message.attachments, tools: message.tools)
            message.clear()
        } else if case .steerUnavailable = delivery {
            session.reportSteeringUnavailable("This turn can’t be steered right now.")
        } else {
            Task {
                guard let delivery = await session.send(message.text, attachments: message.attachments, tools: message.tools,
                                                        expectedSteeringTurnID: delivery.steeringTurnID) else { return }
                if case .steered(let id) = delivery { receipt = "Steering accepted · Turn \(id.suffix(8))" }
                message.clear()
            }
        }
    }
}

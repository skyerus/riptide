import RiptideCore
import SwiftUI

struct ChatScreen: View {
    let model: AgentChatModel
    var voiceRemote: RemoteProfile? = nil
    var remoteStore: RemoteStore? = nil
    var initialChatID: String? = nil
    var showSideChats: (() -> Void)? = nil
    @State private var showModelPicker = false
    @State private var composerHeight: CGFloat = 0
    @State private var landing = true
    @State private var couldNotOpen = false
    @State private var openAttempt = 0
    @State private var viewport = TranscriptViewport()
    @State private var showsCompletedToolCalls = false
    @State private var pairingVoice = false
    @State private var showVoiceSettings = false
    @State private var pairAfterVoiceSettings = false
    @State private var voiceError: String?
    @State private var activeBrowserSession: RemoteBrowserSessionRequest?
    @State private var focusAfterHandback: String?
    @State private var connectingHermes: UUID?
    @State private var hermesPairingAttempt: HermesPairingAttempt?
    @State private var composerFocused = false
    @State private var showUsage = false
    @State private var showJobsSheet = false
    @State private var highlightedJobID: String?
    @State private var showQueueSheet = false
    @State private var delayedHeaderStatus: String?
    @State private var delayedHeaderStatusShownAt: ContinuousClock.Instant?
    @State private var highlightedCitation: AssistantCitation?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var citeErrorAlert: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WorkspaceState.self) private var workspace

    private var agentName: String { workspace.agent(model.target.id)?.name ?? model.target.name }
    private var title: String {
        let id = chatKey.chat
        if id == model.target.mainSessionID { return model.title(for: id) }
        return model.sessions.first { $0.id == id }?.title ?? workspace.displayName(for: chatKey)
    }
    private var chatActionsAvailable: Bool { !landing && !couldNotOpen && isSelected && chatState.loaded }

    private var chatKey: WorkspaceChatID {
        .init(workspace: model.target.id, chat: initialChatID ?? model.target.mainSessionID)
    }
    private var chatState: AgentChatModel.ChatState { model.state(for: chatKey.chat) }
    private var isSelected: Bool { model.selectedID == chatKey.chat }
    private var activeRuntimeID: String? {
        chatState.configOptions.first { $0.category == .executionRuntime }?.currentValue
    }
    private var usesAntigravity: Bool {
        activeRuntimeID == "antigravity_acp"
    }
    private var usageExecutorName: String {
        switch activeRuntimeID {
        case "antigravity_acp": "Antigravity"
        case "codex_app_server": "Codex"
        default: agentName
        }
    }
    private var activeVoiceHarness: VoiceHarness {
        VoiceHarness.forRuntime(activeRuntimeID)
    }
    private var showsVoiceSettingsAction: Bool {
        if voiceRemote?.kind.supportsNativeVoicePairing == true { return true }
        #if DEBUG
        return model.target.id == "antigravity" || model.target.id == "hermes"
        #else
        return false
        #endif
    }
    private var voiceSettingsRoutes: [VoiceHarnessRoute] {
        if let voiceRemote, let remoteStore {
            let codexRoute = VoiceHarnessRoute(
                harness: .codex,
                unavailableMessage: voiceRemote.canUseSSHTalk && remoteStore.voice(for: voiceRemote) == nil
                    ? nil
                    : "This voice route uses the host’s configured voice.",
                loadCatalog: voiceRemote.canUseSSHTalk && remoteStore.voice(for: voiceRemote) == nil ? {
                    try await remoteStore.voiceCatalog(for: voiceRemote, harness: .codex)
                } : nil,
                makePreviewClient: { remoteStore.voicePreviewClient(for: voiceRemote, harness: .codex) }
            )
            if voiceRemote.kind == .hermes && voiceRemote.canUseSSHTalk {
                let agySupported = chatState.supportsAntigravityCall || usesAntigravity
                let antigravityRoute = VoiceHarnessRoute(
                    harness: .antigravity,
                    unavailableMessage: agySupported ? nil : "Google Antigravity calls aren’t enabled on this paired host.",
                    loadCatalog: agySupported ? {
                        try await remoteStore.voiceCatalog(for: voiceRemote, harness: .antigravity)
                    } : nil,
                    makePreviewClient: agySupported ? {
                        remoteStore.voicePreviewClient(for: voiceRemote, harness: .antigravity)
                    } : nil
                )
                return [codexRoute, antigravityRoute]
            }
            return [codexRoute]
        }
        #if DEBUG
        if model.target.id == "antigravity" || model.target.id == "hermes" {
            return [
                VoiceHarnessRoute(
                    harness: .codex,
                    loadCatalog: { VoiceRouteCatalog(voices: VoiceCatalog.codexDefaults.map(\.id), supportsPreview: true) },
                    simulatePreview: true
                ),
                VoiceHarnessRoute(
                    harness: .antigravity,
                    loadCatalog: { VoiceRouteCatalog(voices: VoiceCatalog.antigravityDefaults.map(\.id), supportsPreview: true) },
                    simulatePreview: true
                ),
            ]
        }
        #endif
        return []
    }
    private var activeModelID: String? {
        chatState.configOptions.first { $0.category == .model }?.currentValue ?? chatState.modelName
    }
    private var displayedContext: ContextUsage? {
        chatState.context ?? workspace.lastReportedContext(for: chatKey, model: activeModelID)
    }
    private var usageRoute: ChatUsageRoute {
        let chatID = chatKey.chat
        let runtimeID = activeRuntimeID
        return ChatUsageRoute(
            executorName: usageExecutorName,
            activeModelID: activeModelID,
            cachedSnapshot: chatState.subscriptionUsage(forRuntime: runtimeID),
            load: { try await model.loadSubscriptionUsage(sessionID: chatID, runtimeID: runtimeID) }
        )
    }
    private var dictationTranscriber: DictationTranscriber? {
        if usesAntigravity {
            guard chatState.supportsAntigravityDictation, let voiceRemote, let credential = remoteStore?.bearer(for: voiceRemote),
                  let dictation = voiceRemote.makeAntigravityDictation(credential: credential, sessionID: chatKey.chat)
            else { return nil }
            return dictation.transcribe
        }
        if let voiceRemote, chatState.supportsDictation || voiceRemote.kind == .hermes,
           let bearer = remoteStore?.bearer(for: voiceRemote),
           let dictation = voiceRemote.makeACPDictation(credential: bearer) {
            return dictation.transcribe
        }
        return model.target.id == "hermes" ? DictationFixture.transcribe : nil
    }

    private var pickerIsOpen: Bool {
        showModelPicker && isSelected && composerSettings.hasChoices
    }

    private var composerSettings: ChatComposerSettings {
        let chatID = chatKey.chat
        let chat = chatState
        return .init(options: chat.configOptions, reportedModelName: chat.modelName, configuring: chat.configuring,
                     working: chat.working, error: chat.configError) { id, value in
            await model.setConfigOption(id, value: value, sessionID: chatID)
            return model.selectedID == chatID && model.selected.configOptions.contains { $0.id == id && $0.currentValue == value }
        }
    }

    private var hasVisiblePairingRequest: Bool {
        chatState.permissions.contains { HermesPairingInvitation($0) != nil } && pairingConnector() != nil
    }

    private var awaitingHistory: Bool {
        let chat = chatState
        guard !chat.hasDisplayHistory, chat.permissions.isEmpty, chat.error == nil else { return false }
        guard !chat.loaded else { return false }
        switch model.connectionPhase {
        case .connecting, .reconnecting, .connected:
            return true
        case .idle:
            return chat.loading || landing
        case .offline:
            return false
        }
    }

    private var activeToolTitle: String? {
        let activeCalls = chatState.transcript.activeToolCalls
        let current = activeCalls.last { $0.status == nil || $0.status == "in_progress" || $0.status == "pending" }
        guard let title = current?.displayTitle, !title.isEmpty else {
            return nil
        }
        return title
    }

    private var activePurchaseApproval: (entryID: UUID, submission: PurchaseApprovalSubmission)? {
        chatState.transcript.activePurchaseApproval(working: chatState.working)
    }

    private var floatingStatus: FloatingTurnStatus? {
        let chat = chatState
        if chat.working {
            // Avoid duplicating the live tool or approval status when an inline progress card is already visible.
            let showsInlineWorkLog = !hasVisiblePairingRequest && !chat.transcript.activeToolCalls.isEmpty
            let showsInlinePurchaseApprovalWork = !hasVisiblePairingRequest
                && chat.transcript.activeCompaction == nil
                && chat.transcript.activeToolCalls.isEmpty
                && activePurchaseApproval != nil
            if (!showsInlineWorkLog && !showsInlinePurchaseApprovalWork) || !viewport.follow.following {
                let fallbackLabel = activePurchaseApproval != nil ? "Completing order" : "Working"
                return .working(label: activeToolTitle ?? fallbackLabel, startedAt: chat.turnStartedAt)
            }
            return nil
        }
        // Transient connecting/reconnecting/syncing states stay in the header
        // subtitle so the composer area never jumps. Only genuine offline failures float here.
        if !chat.loaded, case .offline(let message) = model.connectionPhase {
            let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (trimmed?.isEmpty == false) ? trimmed! : "Offline"
            return .offline(label: label)
        }
        return nil
    }

    private var rawHeaderStatusLabel: String? {
        let chat = chatState
        guard !chat.loaded else { return nil }
        switch model.connectionPhase {
        case .reconnecting(let attempt):
            return attempt > 1 ? "Retrying connection…" : "Reconnecting…"
        case .connecting:
            if chat.connectionLost { return "Reconnecting…" }
            return chat.hasDisplayHistory ? "Syncing messages…" : "Loading messages…"
        case .connected, .idle:
            guard chat.loading else { return nil }
            return chat.hasDisplayHistory ? "Syncing messages…" : "Loading messages…"
        case .offline:
            return nil
        }
    }

    private struct HeaderStatusKey: Equatable {
        let chat: WorkspaceChatID
        let label: String?
    }

    private var disconnectedChat: WorkspaceChatID? {
        guard scenePhase == .active, !landing, !couldNotOpen, isSelected, chatState.connectionLost,
              !chatState.loading, !model.connectionPhase.isConnectingOrReconnecting else { return nil }
        return chatKey
    }

    var body: some View {
        let moonpoolVisible = workspace.calls.presentation == nil
            && activeBrowserSession == nil
            && !showUsage
            && !showJobsSheet
            && !showQueueSheet
            && !showVoiceSettings
        return VStack(spacing: 0) {
            if couldNotOpen {
                ContentUnavailableView {
                    Label("Chat unavailable", systemImage: "bubble.left")
                } description: {
                    Text(model.listError ?? "This connector didn’t list the saved chat.")
                } actions: {
                    Button("Retry") { openAttempt += 1 }
                        .buttonStyle(.borderedProminent)
                    Button("Open Main Chat") {
                        workspace.openMainChat(model.target.id)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                chat
            }
        }
        .moonpoolChat(agentID: chatKey.workspace, working: chatState.working, visible: moonpoolVisible)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ThreadHeaderBar(
                    title: title,
                    agentName: agentName,
                    agent: workspace.agent(chatKey.workspace),
                    working: chatState.working,
                    connectionStatus: workspace.connectionStatus(for: chatKey.workspace),
                    modelBadge: chatState.modelName,
                    statusLabel: delayedHeaderStatus
                )
                .accessibilityIdentifier("chat-heading")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("New thread", systemImage: "square.and.pencil") {
                    showModelPicker = false
                    composerFocused = false
                    workspace.presentNewThread(workspaceID: chatKey.workspace)
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("chat-new-thread")
                if voiceRemote?.kind.supportsNativeVoicePairing == true {
                    Button("Call in this chat", systemImage: "phone") { startCall(in: chatKey) }
                        .labelStyle(.iconOnly)
                        .disabled(!isSelected || !chatState.loaded || !workspace.calls.canOpen(chat: chatKey))
                        .accessibilityIdentifier("native-call-in-chat")
                        .contextMenu {
                            Button("New voice chat", systemImage: "plus.bubble") {
                                guard let voiceRemote, let remoteStore else { return }
                                guard remoteStore.hasVoiceRoute(for: voiceRemote) else { pairingVoice = true; return }
                                Task {
                                    if await model.createChat(openClaw: voiceRemote.kind == .openClaw) {
                                        let created = WorkspaceChatID(workspace: chatKey.workspace, chat: model.selectedID)
                                        startCall(in: created)
                                        workspace.open(created.workspace, chat: created.chat)
                                    } else if let error = model.listError {
                                        voiceError = error
                                    }
                                }
                            }
                            .disabled(!isSelected || !chatState.loaded || model.creatingChat || chatState.working || !workspace.calls.canOpen())
                            Button("Voice settings", systemImage: "gearshape") { showVoiceSettings = true }
                        }
                }
                Menu {
                    if let sender = model.localSender {
                        Section {
                            Label("Sending as \(sender)", systemImage: "person.fill")
                                .accessibilityIdentifier("chat-local-sender")
                        }
                    }
                    if let showSideChats {
                        SideChatsButton(action: showSideChats)
                    }
                    if workspace.canOpenTerminal(for: chatKey.workspace) {
                        let liveTerminals = workspace.terminals.liveSessions(for: chatKey.workspace)
                        if liveTerminals.isEmpty {
                            Button("Open terminal", systemImage: "terminal") {
                                showModelPicker = false
                                composerFocused = false
                                workspace.openTerminal(for: chatKey.workspace, chat: chatKey)
                            }
                            .accessibilityIdentifier("chat-menu-open-terminal")
                        } else {
                            Menu("Terminal (\(liveTerminals.count))", systemImage: "terminal") {
                                ForEach(liveTerminals) { session in
                                    Button(session.displayLabel, systemImage: "terminal") {
                                        showModelPicker = false
                                        composerFocused = false
                                        workspace.openTerminal(for: chatKey.workspace, chat: chatKey, terminalID: session.terminalId)
                                    }
                                }
                                Divider()
                                Button("Open new terminal", systemImage: "plus") {
                                    showModelPicker = false
                                    composerFocused = false
                                    let nextID = TerminalMenuLogic.nextTerminalID(existingIDs: liveTerminals.map(\.terminalId))
                                    workspace.openTerminal(for: chatKey.workspace, chat: chatKey, terminalID: nextID)
                                }
                            }
                            .accessibilityIdentifier("chat-menu-open-terminal")
                        }
                    }
                    let isPinned = workspace.isPinnedThread(chatKey)
                    Button(isPinned ? "Unpin thread" : "Pin thread",
                           systemImage: isPinned ? "pin.slash" : "pin") {
                        workspace.togglePinnedThread(chatKey)
                    }
                    .accessibilityIdentifier("chat-pin-thread")
                    let isSettled = workspace.isSettledThread(chatKey)
                    Button(isSettled ? "Move to Active" : "Settle thread",
                           systemImage: isSettled ? "arrow.uturn.backward.circle" : "checkmark.circle") {
                        workspace.toggleSettledThread(chatKey)
                    }
                    .accessibilityIdentifier("chat-settle-thread")
                    Button("Reconnect now", systemImage: "arrow.clockwise") {
                        workspace.reconnectWorkspace(chatKey.workspace)
                    }
                    .accessibilityIdentifier("chat-reconnect")
                    Divider()
                    if chatActionsAvailable {
                        Button {
                            showModelPicker = false
                            composerFocused = false
                            highlightedJobID = nil
                            showJobsSheet = true
                        } label: {
                            let activeJobs = model.activeJobsCount
                            Label(activeJobs > 0 ? "Jobs (\(activeJobs))" : "Jobs", systemImage: "clock")
                        }
                        .accessibilityIdentifier("chat-jobs")
                        Button("Usage", systemImage: "gauge.with.dots.needle.67percent") {
                            showModelPicker = false
                            composerFocused = false
                            showUsage = true
                        }
                        .accessibilityIdentifier("chat-usage")
                        if showsVoiceSettingsAction {
                            Button("Voice settings", systemImage: "waveform") {
                                showModelPicker = false
                                composerFocused = false
                                showVoiceSettings = true
                            }
                            .accessibilityIdentifier("chat-voice-settings")
                        }
                    }
                    if chatState.displayTranscript.hasCompletedToolCalls {
                        ToolCallsMenuButton(showsCompletedCalls: $showsCompletedToolCalls)
                    }
                    FollowUpButton(chat: chatKey, title: title)
                    if chatActionsAvailable, let remote = voiceRemote, remote.canOpenHermesScreen,
                       let credential = remoteStore?.bearer(for: remote) {
                        Button("Open VPS browser", systemImage: "globe") {
                            openBrowser(remote, credential: credential)
                        }
                        .accessibilityIdentifier("open-hermes-browser")
                    } else if canOpenFixtureBrowser {
                        Button("Open VPS browser", systemImage: "globe") {
                            openFixtureBrowser()
                        }
                        .accessibilityIdentifier("open-hermes-browser")
                    }
                    WorkspaceSearchButton()
                    Button("Open Threads", systemImage: "tray") { workspace.showSidebar(.inbox) }
                } label: {
                    Label("Chat actions", systemImage: "ellipsis")
                }
                .disabled(couldNotOpen)
                .accessibilityIdentifier("chat-actions")
            }
        }
        .sheet(isPresented: $showQueueSheet) {
            ChatQueueSheet(
                model: model,
                sessionID: chatKey.chat,
                isSelected: isSelected
            )
        }
        .sheet(isPresented: $pairingVoice) {
            if let voiceRemote, let remoteStore { PairNativeVoiceScreen(remote: voiceRemote, store: remoteStore) }
        }
        .sheet(isPresented: $showUsage) {
            SubscriptionUsageSheet(route: usageRoute, context: displayedContext,
                                   contextIsLastReported: chatState.context == nil)
        }
        .sheet(isPresented: $showJobsSheet) {
            AgentJobsSheet(
                agentName: agentName,
                model: model,
                highlightedJobID: highlightedJobID,
                onEditInChat: { draft in
                    showJobsSheet = false
                    workspace.drafts[chatKey] = draft
                    composerFocused = true
                }
            )
        }
        .fullScreenCover(item: $activeBrowserSession, onDismiss: {
            if focusAfterHandback == model.selectedID { composerFocused = true }
            focusAfterHandback = nil
        }) { session in
            let onDismissToChat: () -> Void = {
                guard model.selectedID == session.chatID else { return }
                focusAfterHandback = session.chatID
            }
            let onDoneNotifyAgent: () -> Void = {
                guard model.selectedID == session.chatID else { return }
                if let card = session.sourceCard {
                    let submission = ActionCardSubmission(
                        cardID: card.id,
                        actionID: "browser_done",
                        actionLabel: "Finished in browser",
                        submittedText: nil
                    )
                    let prompt = submission.formattedPrompt()
                    deliverFollowUpPrompt(prompt)
                } else {
                    let prompt = "Finished in the browser — you can continue."
                    deliverFollowUpPrompt(prompt)
                }
            }
            #if DEBUG
            if session.isFixture {
                HermesScreen(
                    transport: RemoteBrowserFixtureTransport.make(initialURL: session.sourceCard?.browserURL),
                    onDismissToChat: onDismissToChat,
                    onDoneNotifyAgent: onDoneNotifyAgent
                )
            } else if let remote = session.remote {
                HermesScreen(
                    remote: remote,
                    credential: session.credential,
                    onDismissToChat: onDismissToChat,
                    onDoneNotifyAgent: onDoneNotifyAgent
                )
            }
            #else
            if let remote = session.remote {
                HermesScreen(
                    remote: remote,
                    credential: session.credential,
                    onDismissToChat: onDismissToChat,
                    onDoneNotifyAgent: onDoneNotifyAgent
                )
            }
            #endif
        }
        .sheet(isPresented: $showVoiceSettings, onDismiss: {
            if pairAfterVoiceSettings { pairAfterVoiceSettings = false; pairingVoice = true }
        }) {
            let routes = voiceSettingsRoutes
            if !routes.isEmpty {
                AgentVoiceSettings(
                    workspaceID: chatKey.workspace,
                    routes: routes,
                    initialHarness: activeVoiceHarness,
                    pair: voiceRemote != nil ? {
                        pairAfterVoiceSettings = true
                        showVoiceSettings = false
                    } : nil
                )
            }
        }
        .alert("Voice call unavailable", isPresented: Binding(
            get: { voiceError != nil }, set: { if !$0 { voiceError = nil } }
        )) {
            if usesAntigravity {
                Button("OK", role: .cancel) {}
            } else {
                Button("Voice settings") { pairingVoice = true }
                Button("Cancel", role: .cancel) {}
            }
        } message: { Text(voiceError ?? "") }
        .task(id: openAttempt) {
            if let id = initialChatID, id != model.target.mainSessionID {
                landing = !chatState.hasDisplayHistory
                couldNotOpen = false
                let opened = await model.openSavedChat(id)
                guard !Task.isCancelled else { return }
                couldNotOpen = !opened && !chatState.hasDisplayHistory
            } else {
                model.selectMain()
                landing = false
                await model.showMain()
            }
            guard !Task.isCancelled else { return }
            landing = false
            visit()
            if model.jobsSnapshot == nil {
                Task { _ = try? await model.loadJobs() }
            }
        }
        .onChange(of: chatState.working) { showsCompletedToolCalls = false }
        .onChange(of: hasVisiblePairingRequest) {
            if hasVisiblePairingRequest, workspace.drafts[chatKey].isEmpty { composerFocused = false }
        }
        .onChange(of: title) { visit() }
        .onChange(of: chatState.loaded) { visit() }
        .onChange(of: chatState.compactionRevision) {
            if chatState.compactionRevision > 0, chatState.context == nil {
                workspace.clearReportedContext(for: chatKey)
            }
        }
        .onChange(of: chatKey) {
            delayedHeaderStatus = nil
            delayedHeaderStatusShownAt = nil
            viewport.jumpToLatest()
            consumePendingCitationJumpIfNeeded()
        }
        .task(id: HeaderStatusKey(chat: chatKey, label: rawHeaderStatusLabel)) {
            let target = rawHeaderStatusLabel
            let delay: Duration = .milliseconds(400)
            if let target {
                if delayedHeaderStatus == nil {
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled else { return }
                }
                delayedHeaderStatus = target
                delayedHeaderStatusShownAt = ContinuousClock.now
            } else if delayedHeaderStatus != nil {
                if let shownAt = delayedHeaderStatusShownAt {
                    let elapsed = shownAt.duration(to: ContinuousClock.now)
                    if elapsed < delay {
                        do { try await Task.sleep(for: delay - elapsed) } catch { return }
                    }
                }
                guard !Task.isCancelled else { return }
                delayedHeaderStatus = nil
                delayedHeaderStatusShownAt = nil
            }
        }
        .task(id: disconnectedChat) {
            if let disconnectedChat { await model.open(disconnectedChat.chat) }
        }
        .alert("Could not add quote", isPresented: Binding(
            get: { citeErrorAlert != nil },
            set: { if !$0 { citeErrorAlert = nil } }
        )) {
            Button("OK", role: .cancel) { citeErrorAlert = nil }
        } message: {
            Text(citeErrorAlert ?? "")
        }
        .onChange(of: chatState.loaded) { _, loaded in
            if loaded { consumePendingCitationJumpIfNeeded() }
        }
        .onChange(of: workspace.pendingCitationJump) {
            consumePendingCitationJumpIfNeeded()
        }
        .onDisappear {
            highlightClearTask?.cancel()
            highlightClearTask = nil
            workspace.leave(chatKey)
        }
    }

    private func deliverFollowUpPrompt(_ prompt: String) {
        viewport.jumpToLatest()
        if model.submit(prompt) { return }
        if workspace.alwaysSteer && model.selected.working && model.selected.canSteer {
            let sessionID = model.selectedID
            Task {
                if !(await model.steer(prompt, in: sessionID, allowQueueFallback: false)) {
                    _ = model.enqueue(prompt, in: sessionID)
                }
            }
        } else {
            _ = model.enqueue(prompt, in: model.selectedID)
        }
    }

    private func submitDraft(_ draft: Binding<String>, attachments: Binding<[ChatAttachment]>,
                             in chat: WorkspaceChatID, action: FollowUpAction) {
        let message = ComposerDraft(text: draft, files: attachments)
        let selected = model.selected
        guard canSubmit(in: chat.chat), message.hasContent else { return }
        viewport.jumpToLatest()
        if !selected.loaded {
            if model.enqueue(message.text, attachments: message.attachments, in: chat.chat) { message.clear() }
            return
        }
        switch action {
        case .queue:
            if model.enqueue(message.text, attachments: message.attachments, in: chat.chat) { message.clear() }
        case .steer:
            if selected.working {
                Task {
                    if await model.steer(message.text, attachments: message.attachments, in: chat.chat,
                                         allowQueueFallback: !workspace.alwaysSteer) {
                        message.clear()
                    }
                }
            } else if message.attachments.isEmpty {
                if model.submit(message.text) { message.clear() }
            } else {
                _ = model.submit(message.text, attachments: message.attachments, onWritten: message.clear,
                                 onRejected: message.restoreIfEmpty)
            }
        case .steerUnavailable:
            if !selected.working {
                if message.attachments.isEmpty {
                    if model.submit(message.text) { message.clear() }
                } else {
                    _ = model.submit(message.text, attachments: message.attachments, onWritten: message.clear,
                                     onRejected: message.restoreIfEmpty)
                }
            } else if !message.attachments.isEmpty && selected.canSteer && !selected.canSteer(attachments: message.attachments) {
                model.reportSteeringUnavailable("This host can’t steer image attachments while a reply is running.", in: chat.chat)
            } else {
                Task {
                    if await model.steer(message.text, attachments: message.attachments, in: chat.chat,
                                         allowQueueFallback: false) { message.clear() }
                }
            }
        case .send:
            if selected.working && !selected.canSteer(attachments: message.attachments) {
                if workspace.alwaysSteer {
                    let reason = !message.attachments.isEmpty && selected.canSteer
                        ? "This host can’t steer image attachments while a reply is running."
                        : "This reply can’t be steered right now."
                    model.reportSteeringUnavailable(reason, in: chat.chat)
                } else if model.enqueue(message.text, attachments: message.attachments, in: chat.chat) {
                    message.clear()
                }
            } else if selected.working {
                Task {
                    if await model.steer(message.text, attachments: message.attachments, in: chat.chat,
                                         allowQueueFallback: !workspace.alwaysSteer) {
                        message.clear()
                    }
                }
            } else if message.attachments.isEmpty {
                if model.submit(message.text) { message.clear() }
            } else {
                _ = model.submit(message.text, attachments: message.attachments, onWritten: message.clear,
                                 onRejected: message.restoreIfEmpty)
            }
        }
    }

    private func canSubmit(in sessionID: String) -> Bool {
        let selected = model.selected
        guard model.selectedID == sessionID, !selected.configuring, !selected.stopping,
              !selected.steering, !selected.sendingAttachmentDraft else { return false }
        return selected.loaded || model.canQueueWhileConnecting(in: sessionID)
    }

    private var chat: some View {
        let chatKey = self.chatKey
        let settings = isSelected ? composerSettings : ChatComposerSettings()
        let selected = chatState
        let loading = awaitingHistory
        return transcript
        .accessibilityHidden(loading || pickerIsOpen)
        .allowsHitTesting(!loading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { content in
            content.opacity(loading ? 0 : 1)
                .overlay {
                    if loading { ChatHistorySkeleton().transition(.opacity) }
                }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposerInset(
                workspace: workspace,
                model: model,
                chatKey: chatKey,
                agentName: agentName,
                selected: selected,
                isSelected: isSelected,
                settings: settings,
                floatingStatus: floatingStatus,
                showScrollToEnd: !pickerIsOpen && !viewport.follow.following,
                showModelPicker: $showModelPicker,
                composerFocused: $composerFocused,
                usageRoute: usageRoute,
                chatActionsAvailable: chatActionsAvailable,
                canSubmit: canSubmit(in: chatKey.chat),
                transcribe: dictationTranscriber,
                onRetryConnection: { Task { await model.reconnectNow() } },
                onOpenQueue: { showQueueSheet = true },
                onScrollToEnd: { viewport.jumpToLatest() },
                onOpenUsage: {
                    showModelPicker = false
                    composerFocused = false
                    showUsage = true
                },
                onStop: { Task { await model.stop() } },
                onOpenCitationSource: { openCitationSource($0) },
                onSubmitDraft: { draft, attachments, action in
                    submitDraft(draft, attachments: attachments, in: chatKey, action: action)
                }
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                if abs(composerHeight - $0) > 0.5 { composerHeight = $0 }
            }
        }
        .modifier(ChatModelPicker(settings: settings, composerHeight: composerHeight,
                                  chatID: chatKey.chat, isExpanded: $showModelPicker))
    }

    private func visit() {
        if !landing && !couldNotOpen && isSelected && (chatState.loaded || chatState.hasDisplayHistory) {
            workspace.visit(chatKey, title: title)
        }
        consumePendingCitationJumpIfNeeded()
    }

    private func citeAssistantText(_ citation: AssistantCitation) {
        let updated = AssistantCitation.appending(citation, to: workspace.drafts[chatKey])
        guard AssistantCitation.draftWithinLimit(updated) else {
            citeErrorAlert = "This quote would make the message too long to send. Shorten the draft or select less text."
            return
        }
        workspace.drafts[chatKey] = updated
        composerFocused = true
    }

    private func openCitationSource(_ citation: AssistantCitation) {
        if citation.environmentId == chatKey.workspace && citation.threadId == chatKey.chat {
            jumpAndHighlightCitation(citation)
        } else {
            workspace.pendingCitationJump = citation
            workspace.open(citation.environmentId, chat: citation.threadId)
        }
    }

    private func consumePendingCitationJumpIfNeeded() {
        guard let pending = workspace.pendingCitationJump,
              pending.environmentId == chatKey.workspace,
              pending.threadId == chatKey.chat,
              chatState.loaded || chatState.hasDisplayHistory else { return }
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

    private struct RemoteBrowserSessionRequest: Identifiable {
        let id = UUID()
        let remote: RemoteProfile?
        let credential: String
        let chatID: String
        let sourceCard: ActionCard?
        let isFixture: Bool
    }

    private var canOpenFixtureBrowser: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_BROWSER_DEMO"] == "1"
        #else
        return false
        #endif
    }

    private var canOpenVPSBrowser: Bool {
        if let remote = voiceRemote, remote.canOpenHermesScreen, remoteStore?.bearer(for: remote) != nil {
            return true
        }
        return canOpenFixtureBrowser
    }

    private func openBrowser(
        _ remote: RemoteProfile,
        credential: String,
        sourceCard: ActionCard? = nil
    ) {
        composerFocused = false
        activeBrowserSession = RemoteBrowserSessionRequest(
            remote: remote,
            credential: credential,
            chatID: model.selectedID,
            sourceCard: sourceCard,
            isFixture: false
        )
    }

    private func openFixtureBrowser(sourceCard: ActionCard? = nil) {
        composerFocused = false
        activeBrowserSession = RemoteBrowserSessionRequest(
            remote: nil,
            credential: "",
            chatID: model.selectedID,
            sourceCard: sourceCard,
            isFixture: true
        )
    }

    private func openBrowserFromCard(_ card: ActionCard) {
        if let remote = voiceRemote, remote.canOpenHermesScreen, let credential = remoteStore?.bearer(for: remote) {
            openBrowser(remote, credential: credential, sourceCard: card)
        } else if canOpenFixtureBrowser {
            openFixtureBrowser(sourceCard: card)
        }
    }

    private func openCurrentVPSBrowser() {
        if let remote = voiceRemote, remote.canOpenHermesScreen, let credential = remoteStore?.bearer(for: remote) {
            openBrowser(remote, credential: credential)
        } else if canOpenFixtureBrowser {
            openFixtureBrowser()
        }
    }

    private func startCall(in chat: WorkspaceChatID) {
        guard let voiceRemote, let remoteStore, model.selectedID == chat.chat, model.selected.loaded else { return }
        if let active = workspace.calls.active {
            if active.chat == chat { workspace.calls.resume() }
            return
        }
        do {
            let link: NativeVoiceLink
            if usesAntigravity {
                guard chatState.supportsAntigravityCall, let credential = remoteStore.bearer(for: voiceRemote),
                      let talk = voiceRemote.makeAntigravitySSHTalk(credential: credential) else {
                    throw NativeVoiceError.antigravityCallUnavailable
                }
                link = .hermesTalk(talk, allowsVoiceSelection: true)
            } else {
                guard remoteStore.hasVoiceRoute(for: voiceRemote) else { pairingVoice = true; return }
                link = try remoteStore.voiceLink(for: voiceRemote)
            }
            let call = NativeAgentCall(name: agentName, model: model, locator: chat, link: link,
                                       harness: activeVoiceHarness, workspace: workspace) {
                AnyView(Group {
                    if model.selectedID == chat.chat {
                        ForEach(model.selected.permissions) { permissionCard($0) }
                    }
                })
            }
            workspace.calls.present(.native(call))
        } catch {
            voiceError = error.localizedDescription
        }
    }

    private enum TranscriptBlock: Identifiable {
        case entry(ChatEntry, position: Int, showsSenderHeader: Bool)
        case toolGroup(id: UUID, tools: [ToolActivity])

        var id: UUID {
            switch self {
            case .entry(let entry, _, _): entry.id
            case .toolGroup(let id, _): id
            }
        }
    }

    private func buildTranscriptBlocks(from entries: [ChatEntry], localSender: String?) -> (blocks: [TranscriptBlock], messageCount: Int) {
        var blocks: [TranscriptBlock] = []
        var messageCount = 0
        var pendingToolID: UUID?
        var pendingTools: [ToolActivity] = []
        var previousPeerSender: String?

        func flushTools() {
            if let groupID = pendingToolID, !pendingTools.isEmpty {
                blocks.append(.toolGroup(id: groupID, tools: pendingTools))
                previousPeerSender = nil
            }
            pendingToolID = nil
            pendingTools.removeAll(keepingCapacity: true)
        }

        for entry in entries {
            if case .tool(let activity) = entry.content {
                if activity.isQuietProfileHousekeeping { continue }
                if pendingToolID == nil { pendingToolID = entry.id }
                pendingTools.append(activity)
            } else {
                flushTools()
                if entry.isConversationMessage { messageCount += 1 }
                let showsSenderHeader: Bool
                if case .message(.user, _) = entry.content,
                   let sender = entry.sender,
                   !SenderAttribution.isLocalSender(sender, localSender: localSender) {
                    showsSenderHeader = previousPeerSender?.localizedCaseInsensitiveCompare(sender) != .orderedSame
                    previousPeerSender = sender
                } else {
                    showsSenderHeader = false
                    previousPeerSender = nil
                }
                blocks.append(.entry(entry, position: messageCount, showsSenderHeader: showsSenderHeader))
            }
        }
        flushTools()
        return (blocks, messageCount)
    }

    private var transcript: some View {
        let chat = chatState
        let history = chat.displayTranscript
        let localSender = model.localSender
        let latestLocalUserMessageID = history.latestLocalUserMessageID(localSender: localSender)
        let activeApproval = chat.transcript.activePurchaseApproval(working: chat.working)
        let actionCardResolutions = ActionCardResolution.resolve(entries: history.entries)
        let entries = history.visibleEntries(showCompletedToolCalls: true)
        let built = buildTranscriptBlocks(from: entries, localSender: localSender)
        let blocks = built.blocks
        let messageCount = built.messageCount
        let calls = workspace.calls.records(in: chatKey)
        let callsByAnchor = calls.isEmpty ? [:] : Dictionary(grouping: calls) { record in
            if case .acpMessages(let count) = record.anchor { return count }
            return -1
        }
        let trailingCalls = calls.isEmpty ? [] : calls.filter {
            if case .acpMessages(let count) = $0.anchor { return count > messageCount }
            return false
        }
        let canOpenBrowser = canOpenVPSBrowser
        let latestAssistantID = chat.transcript.latestAssistantEntryID
        let endsWithRunningTool = transcriptEndsWithRunningTool
        let agent = workspace.agent(chatKey.workspace) ?? WorkspaceAgent(
            id: chatKey.workspace,
            name: agentName,
            connector: "",
            symbol: "sparkles"
        )
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if chat.loaded && chat.transcript.entries.isEmpty && calls.isEmpty {
                    VStack(spacing: 16) {
                        MoonpoolScene(layout: .preview, agentID: agent.id, working: chat.working,
                                      visible: workspace.calls.presentation == nil && activeBrowserSession == nil)
                            .frame(height: 228)
                            .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                                         .init(color: .black, location: 0.28)],
                                                 startPoint: .top, endPoint: .bottom))
                            .padding(.horizontal, -ChatTheme.gutter)
                        Text("What should \(agentName) work on?")
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("empty-chat")
                }
                if let leadingCalls = callsByAnchor[0] {
                    ForEach(leadingCalls) { ChatCallReceipt(record: $0) }
                }
                ForEach(Array(blocks.enumerated()), id: \.element.id) { blockIndex, block in
                    switch block {
                    case .toolGroup(let groupID, let tools):
                        CollapsibleWorkLogGroup(
                            tools: tools,
                            isWorking: false,
                            defaultExpanded: showsCompletedToolCalls
                        )
                        .id("\(groupID.uuidString)-\(showsCompletedToolCalls)")
                    case .entry(let entry, let position, let showsSenderHeader):
                        switch entry.content {
                        case .message(.user, let text):
                            if let invocation = entry.cronInvocation {
                                ChatCronInvocationView(
                                    invocation: invocation,
                                    photos: entry.photos,
                                    model: model,
                                    timestamp: entry.timestamp,
                                    onOpenJobs: { jobID in
                                        showModelPicker = false
                                        composerFocused = false
                                        highlightedJobID = jobID
                                        showJobsSheet = true
                                    }
                                )
                            } else if let peerSender = entry.sender,
                               !SenderAttribution.isLocalSender(peerSender, localSender: localSender) {
                                TranscriptPeerUserMessage(
                                    sender: peerSender,
                                    text: text,
                                    photos: entry.photos,
                                    showsSenderHeader: showsSenderHeader,
                                    timestamp: entry.timestamp,
                                    onOpenCitationSource: { openCitationSource($0) }
                                )
                            } else {
                                let showReceipt = entry.id == latestLocalUserMessageID && entry.id != activeApproval?.entryID
                                TranscriptUserMessage(text: text, photos: entry.photos,
                                                      receipt: showReceipt ? entry.receipt : nil,
                                                      timestamp: entry.timestamp,
                                                      onOpenCitationSource: { openCitationSource($0) })
                            }
                        case .message(.assistant, let text):
                            let precedingBrowserTools: Bool = {
                                guard blockIndex > 0, case .toolGroup(_, let tools) = blocks[blockIndex - 1] else { return false }
                                return RemoteBrowserToolDetector.hasBrowserActivity(in: tools)
                            }()
                            let hasExplicitBrowserCard = text.contains("```action-card") && text.contains("\"browser\"")
                            VStack(alignment: .leading, spacing: 8) {
                                TranscriptAssistantMessage(
                                    text: text, photos: entry.photos,
                                    streaming: !entry.isAssistantProgress && chat.working && !endsWithRunningTool &&
                                        latestAssistantID == entry.id,
                                    imageLoader: chat.loaded ? { id in try await model.readGeneratedImage(id, in: chatKey.chat) } : nil,
                                    openLink: { openURL($0) },
                                    requestBuy: chat.loaded && !chat.working ? { item in
                                        _ = model.submit(item.checkoutPrompt)
                                    } : nil,
                                    purchaseApprovalModel: model,
                                    onPurchaseApproved: { mandate in
                                        deliverFollowUpPrompt(mandate.completionPrompt)
                                    },
                                    onSignetConnected: { completion in
                                        deliverFollowUpPrompt("Connected \(completion.upstreamID) in Agent Signet MCP. Please continue.")
                                    },
                                    actionCardResolutions: actionCardResolutions,
                                    onActionCardSubmit: chat.loaded ? { submission in
                                        deliverFollowUpPrompt(submission.formattedPrompt())
                                    } : nil,
                                    onOpenBrowser: canOpenBrowser ? { card in
                                        openBrowserFromCard(card)
                                    } : nil,
                                    onOpenJobs: { jobID in
                                        showModelPicker = false
                                        composerFocused = false
                                        highlightedJobID = jobID
                                        showJobsSheet = true
                                    },
                                    demoMediaLoader: chat.loaded ? { @MainActor id in try await model.readDemoMedia(id) } : nil,
                                    timestamp: entry.timestamp,
                                    citationSource: AssistantCitationSource(
                                        environmentId: chatKey.workspace,
                                        threadId: chatKey.chat,
                                        messageId: entry.stableMessageID
                                    ),
                                    onCite: { citeAssistantText($0) },
                                    highlightedCitation: highlightedCitation,
                                    allowsCopy: !entry.isAssistantProgress || !chat.working
                                )
                                .id("citation-msg-\(entry.stableMessageID)")
                                if precedingBrowserTools && !hasExplicitBrowserCard && canOpenBrowser {
                                    Button {
                                        openCurrentVPSBrowser()
                                    } label: {
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(Color.green.opacity(0.9))
                                                .frame(width: 6, height: 6)
                                            Image(systemName: "globe")
                                                .font(.caption.weight(.semibold))
                                            Text("Open VPS Browser")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .foregroundStyle(ChatTheme.ink)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(ChatTheme.surface, in: Capsule())
                                        .overlay {
                                            Capsule()
                                                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("message-open-vps-browser")
                                }
                            }
                        case .tool(let activity):
                            CollapsibleWorkLogGroup(
                                tools: [activity],
                                isWorking: false,
                                defaultExpanded: showsCompletedToolCalls
                            )
                        case .contextCompaction(let compaction):
                            ContextCompactionLine(compaction: compaction)
                        case .pairingReceipt(let name, let connected):
                            AgentPairingReceipt(name: name, connected: connected)
                        case .jobChange(let jobCard):
                            ChatJobCardView(
                                card: jobCard,
                                model: model,
                                onOpenJobs: { jobID in
                                    showModelPicker = false
                                    composerFocused = false
                                    highlightedJobID = jobID
                                    showJobsSheet = true
                                }
                            )
                            .id(jobCard.id)
                        }
                        if entry.isConversationMessage, let anchoredCalls = callsByAnchor[position] {
                            ForEach(anchoredCalls) { ChatCallReceipt(record: $0) }
                        }
                    }
                }
                if !trailingCalls.isEmpty {
                    ForEach(trailingCalls) { ChatCallReceipt(record: $0) }
                }
                if workspace.calls.saveFailure == chatKey {
                    Text("This call couldn’t be saved on this device.").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(chat.permissions) { request in
                    permissionCard(request)
                }
                if !chat.loading, let error = chat.error {
                    if chat.hasDisplayHistory {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.muted)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Could not load conversation", systemImage: "wifi.slash")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ChatTheme.warning)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(ChatTheme.muted)
                            if !chat.loaded {
                                Button("Try again") {
                                    Task { await model.reconnectNow() }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(ChatTheme.sidebarAccent)
                                .foregroundStyle(ChatTheme.background)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(ChatTheme.warning.opacity(0.3), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                    }
                } else if !chat.loaded, !chat.loading, !landing, !chat.hasDisplayHistory, chat.permissions.isEmpty,
                          case .offline = model.connectionPhase {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Messages not cached", systemImage: "wifi.slash")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                        Text("Reconnect to load this conversation. You can still compose and queue a message below.")
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.muted)
                        Button("Retry connection") {
                            Task { await model.reconnectNow() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ChatTheme.sidebarAccent)
                        .foregroundStyle(ChatTheme.background)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                }
                if let notice = chat.notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                if !chat.plan.isEmpty {
                    TurnPlanCard(steps: chat.plan)
                }
                if let compaction = chat.transcript.activeCompaction, !hasVisiblePairingRequest {
                    ContextCompactionLine(compaction: compaction)
                } else if chat.working && !hasVisiblePairingRequest && !chat.transcript.activeToolCalls.isEmpty {
                    CollapsibleWorkLogGroup(
                        tools: chat.transcript.activeToolCalls,
                        isWorking: true
                    )
                } else if let activeApproval, !hasVisiblePairingRequest {
                    PurchaseApprovalWorkingCard(
                        submission: activeApproval.submission,
                        startedAt: chat.turnStartedAt
                    )
                }
                TranscriptBottomSentinel()
            }
            .transcriptColumn(bottomPadding: 0)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("chat-transcript")
        .transcriptViewport($viewport, chat: chatKey, composerFocused: composerFocused,
                            showsJumpToLatest: !pickerIsOpen, showsBuiltInJumpToLatest: false)
        .transcriptTimestampReveal()
    }

    private var transcriptEndsWithRunningTool: Bool {
        guard let entry = chatState.transcript.entries.last, case .tool(let tool) = entry.content else { return false }
        return tool.status == "in_progress"
    }

    @ViewBuilder
    private func permissionCard(_ request: PermissionRequest) -> some View {
        if let purchase = PurchaseApprovalInvitation(request) {
            PurchaseApprovalCard(request: request, invitation: purchase, model: model)
        } else if let invitation = HermesPairingInvitation(request), let connector = pairingConnector(for: request.id) {
            AgentPairingCard(
                name: invitation.displayName,
                connecting: connectingHermes == request.id,
                isDisabled: model.selected.stopping || connectingHermes != nil,
                error: hermesPairingAttempt?.requestID == request.id ? hermesPairingAttempt?.error : nil
            ) {
                connectHermes(request, invitation: invitation, connector: connector)
            } skip: {
                if hermesPairingAttempt?.requestID == request.id { hermesPairingAttempt = nil }
                Task { await model.answerPairing(request, connectedName: nil) }
            }
        } else {
            approvalCard(request)
        }
    }

    private struct HermesPairingAttempt {
        let requestID: UUID
        var identity = SSHDeviceIdentity()
        var error: String?
    }

    private typealias PairingConnector = @MainActor (HermesPairingInvitation, SSHDeviceIdentity) async throws -> String

    private func pairingConnector(for requestID: UUID? = nil) -> PairingConnector? {
        #if DEBUG
        if model.target.id == "hermes", AgentPairingFixture.isEnabled {
            let retrying = hermesPairingAttempt?.requestID == requestID && hermesPairingAttempt?.error != nil
            return { invitation, _ in try await AgentPairingFixture.connect(invitation, retrying: retrying) }
        }
        #endif
        guard let store = remoteStore, let source = voiceRemote, source.canOpenHermesScreen,
              let credential = store.bearer(for: source) else { return nil }
        return { invitation, identity in
            let remote = try await source.authorizeHermesPairing(invitation, credential: credential, identity: identity)
            try await store.pair(remote, credential: identity.privateCredential)
            return remote.name
        }
    }

    private func connectHermes(_ request: PermissionRequest, invitation: HermesPairingInvitation,
                               connector: @escaping PairingConnector) {
        guard connectingHermes == nil, model.selected.permissions.contains(request) else { return }
        let previous = hermesPairingAttempt.flatMap { $0.requestID == request.id ? $0 : nil }
        let attempt = previous ?? HermesPairingAttempt(requestID: request.id)
        hermesPairingAttempt = HermesPairingAttempt(requestID: request.id, identity: attempt.identity)
        connectingHermes = request.id
        Task {
            defer { connectingHermes = nil }
            do {
                let name = try await connector(invitation, attempt.identity)
                hermesPairingAttempt = nil
                await model.answerPairing(request, connectedName: name)
            } catch {
                hermesPairingAttempt = HermesPairingAttempt(requestID: request.id, identity: attempt.identity,
                                                            error: error.localizedDescription)
            }
        }
    }

    private func approvalCard(_ request: PermissionRequest) -> some View {
        let actions = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let rejectOption = request.options.first { $0.kind == "reject_once" }
        let allowOption = request.options.first { $0.kind == "allow_once" }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                RiptideIcon(glyph: .shield, size: 13, weight: 1.7)
                    .foregroundStyle(ChatTheme.attention)
                Text("Permission needed")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.attention)
            }

            Text(request.title)
                .font(.body)
                .foregroundStyle(ChatTheme.ink)
                .fixedSize(horizontal: false, vertical: true)

            actions {
                if let rejectOption {
                    Button {
                        Task { await model.answer(request, optionID: rejectOption.id) }
                    } label: {
                        Text(rejectOption.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .background(ChatTheme.raised, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("approval-\(rejectOption.kind)")
                } else {
                    Button {
                        Task { await model.answer(request, optionID: nil) }
                    } label: {
                        Text("Cancel")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .background(ChatTheme.raised, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if let allowOption {
                    Button {
                        Task { await model.answer(request, optionID: allowOption.id) }
                    } label: {
                        Text(allowOption.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChatTheme.background)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .background(ChatTheme.sidebarAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("approval-\(allowOption.kind)")
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.attention.opacity(0.24), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .disabled(model.selected.stopping)
    }

}

private struct ChatQueueSheet: View {
    let model: AgentChatModel
    let sessionID: String
    let isSelected: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var hadMessages = false
    @State private var steeringID: UUID?

    private var chat: AgentChatModel.ChatState { model.state(for: sessionID) }
    private var messages: [QueuedChatMessage] { chat.queuedMessages }

    var body: some View {
        NavigationStack {
            Group {
                if messages.isEmpty {
                    ContentUnavailableView(
                        "No queued messages",
                        systemImage: "text.append",
                        description: Text("Messages sent while the agent is busy or connecting will appear here.")
                    )
                    .foregroundStyle(ChatTheme.muted)
                } else {
                    List {
                        if !chat.loaded {
                            Section {
                                HStack(spacing: 12) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(ChatTheme.attention)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Waiting for connection")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(ChatTheme.ink)
                                        Text("Queued messages send automatically once connected.")
                                            .font(.caption)
                                            .foregroundStyle(ChatTheme.muted)
                                    }
                                    Spacer(minLength: 8)
                                    Button("Retry") {
                                        Task { await model.reconnectNow() }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ChatTheme.sidebarAccent)
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("queue-retry-connection")
                                }
                                .padding(.vertical, 4)
                            }
                            .listRowBackground(ChatTheme.surface)
                        } else if chat.queuePaused {
                            Section {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Queue paused")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(ChatTheme.ink)
                                        Text("Resume to continue delivering queued messages.")
                                            .font(.caption)
                                            .foregroundStyle(ChatTheme.muted)
                                    }
                                    Spacer(minLength: 8)
                                    Button {
                                        model.resumeQueue(in: sessionID)
                                    } label: {
                                        Text("Resume")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(ChatTheme.background)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(ChatTheme.sidebarAccent, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!isSelected)
                                    .accessibilityIdentifier("queue-resume-button")
                                }
                                .padding(.vertical, 4)
                            }
                            .listRowBackground(ChatTheme.surface)
                        }

                        Section {
                            ForEach(messages) { message in
                                queueRow(message)
                                    .listRowBackground(ChatTheme.surface)
                                    .listRowSeparatorTint(ChatTheme.sidebarDivider)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        if chat.sendingQueuedID != message.id && steeringID != message.id {
                                            Button(role: .destructive) {
                                                model.removeQueuedMessage(message.id, in: sessionID)
                                            } label: {
                                                Label("Remove", systemImage: "trash")
                                            }
                                        }
                                    }
                            }
                        } header: {
                            Text(messages.count == 1 ? "1 message waiting" : "\(messages.count) messages waiting")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .textCase(nil)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(ChatTheme.background.ignoresSafeArea())
            .navigationTitle("Queued")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ChatTheme.background)
        .accessibilityIdentifier("chat-queue-sheet")
        .onAppear {
            if !messages.isEmpty { hadMessages = true }
        }
        .onChange(of: messages.count) { _, count in
            if count > 0 {
                hadMessages = true
            } else if hadMessages {
                dismiss()
            }
        }
    }

    @ViewBuilder
    private func queueRow(_ message: QueuedChatMessage) -> some View {
        let isSending = chat.sendingQueuedID == message.id || steeringID == message.id
        let canSendNow = isSelected && chat.loaded && !isSending && chat.sendingQueuedID == nil && steeringID == nil &&
            (chat.queuePaused || !chat.working || chat.canSteer(attachments: message.attachments))

        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(message.displayText.isEmpty ? "Queued attachment" : message.displayText)
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(3)
                if !message.attachments.isEmpty {
                    Label(
                        message.attachments.count == 1 ? "1 attachment" : "\(message.attachments.count) attachments",
                        systemImage: "paperclip"
                    )
                    .font(.caption2)
                    .foregroundStyle(ChatTheme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isSending {
                ProgressView()
                    .controlSize(.small)
                    .tint(ChatTheme.sidebarAccent)
            } else {
                if canSendNow {
                    Button {
                        sendNow(message)
                    } label: {
                        Label("Send now", systemImage: "arrow.up")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.background)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ChatTheme.sidebarAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("queue-send-now-\(message.id.uuidString)")
                }
                Button(role: .destructive) {
                    model.removeQueuedMessage(message.id, in: sessionID)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(ChatTheme.muted)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove queued message")
                .accessibilityIdentifier("queue-remove-\(message.id.uuidString)")
            }
        }
        .padding(.vertical, 4)
    }

    private func sendNow(_ message: QueuedChatMessage) {
        if chat.queuePaused || !chat.working {
            model.resumeQueue(in: sessionID)
            return
        }
        guard chat.canSteer(attachments: message.attachments) else { return }
        steeringID = message.id
        Task {
            let sent = await model.steer(message.text, attachments: message.attachments, in: sessionID)
            if sent {
                model.removeQueuedMessage(message.id, in: sessionID)
            }
            steeringID = nil
        }
    }
}

/// Isolates `workspace.drafts` observation from `ChatScreen` so typing in the composer
/// never invalidates or re-evaluates the message transcript.
private struct ChatComposerInset: View {
    let workspace: WorkspaceState
    let model: AgentChatModel
    let chatKey: WorkspaceChatID
    let agentName: String
    let selected: AgentChatModel.ChatState
    let isSelected: Bool
    let settings: ChatComposerSettings
    let floatingStatus: FloatingTurnStatus?
    let showScrollToEnd: Bool
    @Binding var showModelPicker: Bool
    @Binding var composerFocused: Bool
    let usageRoute: ChatUsageRoute
    let chatActionsAvailable: Bool
    let canSubmit: Bool
    let transcribe: DictationTranscriber?
    let onRetryConnection: () -> Void
    let onOpenQueue: () -> Void
    let onScrollToEnd: () -> Void
    let onOpenUsage: () -> Void
    let onStop: () -> Void
    let onOpenCitationSource: (AssistantCitation) -> Void
    let onSubmitDraft: (Binding<String>, Binding<[ChatAttachment]>, FollowUpAction) -> Void

    var body: some View {
        let attachments = Binding(
            get: { workspace.drafts[attachments: chatKey] },
            set: { workspace.drafts[attachments: chatKey] = $0 }
        )
        let canSteer = selected.canSteer(attachments: attachments.wrappedValue)
        let followUpPlan = FollowUpPolicy.resolve(
            working: selected.working,
            canSteer: canSteer,
            alwaysSteer: workspace.alwaysSteer
        )
        let submission = ChatComposer.Submission(followUpPlan.primary.submission)
        let prompt = switch submission {
        case .send: "Message \(agentName)"
        case .steer: "Follow up"
        case .queue: "Queue a message"
        }
        let draft = Binding(
            get: { workspace.drafts[chatKey] },
            set: { workspace.drafts[chatKey] = $0 }
        )

        VStack(spacing: 0) {
            FloatingWorkingControl(
                status: floatingStatus,
                queuedCount: selected.queuedMessages.count,
                showScrollToEnd: showScrollToEnd,
                onRetryConnection: onRetryConnection,
                onOpenQueue: onOpenQueue,
                onScrollToEnd: onScrollToEnd
            )
            .padding(.bottom, 8)
            if let error = selected.steeringError, !selected.replyTimedOut {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .accessibilityIdentifier("chat-steering-status")
            }
            if selected.replyTimedOut && !selected.working {
                HStack {
                    Text("Reply timed out").foregroundStyle(.secondary)
                    Spacer()
                    Button("Continue") {
                        let followUp = selected.uncertainFollowUp
                        if model.continueAfterTimeout(in: chatKey.chat),
                           let followUp, draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) == followUp {
                            draft.wrappedValue = ""
                        }
                    }
                    .accessibilityIdentifier("chat-continue-after-timeout")
                    .disabled(selected.steering || !selected.loaded || !isSelected)
                }
                .font(.footnote)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
            }
            ChatComposer(
                prompt: prompt,
                chatID: chatKey.chat,
                draft: draft,
                attachments: attachments,
                modelPickerVisible: $showModelPicker,
                editorFocus: $composerFocused,
                acceptsImages: selected.acceptsImages,
                attachmentByteLimit: ChatAttachment.acpByteLimit,
                attachmentsAvailable: isSelected && selected.loaded,
                privateFileTransfer: workspace.privateFileTransfer(for: chatKey.workspace),
                settings: settings,
                context: selected.context,
                contextChat: chatKey,
                usageRoute: usageRoute,
                onOpenUsage: chatActionsAvailable ? onOpenUsage : nil,
                ready: true,
                waitingForConnection: !selected.loaded && model.connectionPhase.isOffline,
                canDictate: isSelected && (selected.loaded || OnDeviceSpeechTranscriber.isAvailable),
                canSubmit: canSubmit,
                transcribe: transcribe,
                submission: submission, stopping: selected.stopping,
                stop: isSelected && selected.canStop ? onStop : nil,
                enqueue: followUpPlan.alternate == .queue ? { onSubmitDraft(draft, attachments, .queue) } : nil,
                onOpenCitationSource: onOpenCitationSource
            ) {
                onSubmitDraft(draft, attachments, followUpPlan.primary)
            }
        }
    }
}

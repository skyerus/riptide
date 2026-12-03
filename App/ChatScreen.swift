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
    @State private var browserHandoff: BrowserHandoff?
    @State private var focusAfterHandback: String?
    @State private var connectingHermes: UUID?
    @State private var hermesPairingAttempt: HermesPairingAttempt?
    @State private var composerFocused = false
    @State private var showUsage = false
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
        return !chat.loaded && chat.error == nil && !chat.hasDisplayHistory && chat.permissions.isEmpty
    }

    private var disconnectedChat: WorkspaceChatID? {
        guard scenePhase == .active, !landing, !couldNotOpen, isSelected, chatState.connectionLost else { return nil }
        return chatKey
    }

    var body: some View {
        VStack(spacing: 0) {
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
        .background(ChatTheme.background.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .toolbar {
            ToolbarItem(placement: .principal) {
                WorkspaceChatHeading(title: title, workspaceName: agentName)
                    .accessibilityIdentifier("chat-heading")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    if let showSideChats {
                        SideChatsButton(action: showSideChats)
                    }
                    if chatActionsAvailable {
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
                        if chatState.transcript.hasCompletedToolCalls {
                            ToolCallsMenuButton(showsCompletedCalls: $showsCompletedToolCalls)
                        }
                        FollowUpButton(chat: chatKey, title: title)
                        if let remote = voiceRemote, remote.canOpenHermesScreen,
                           let credential = remoteStore?.bearer(for: remote) {
                            Button("Open Hermes browser", systemImage: "macwindow") {
                                openBrowser(remote, credential: credential)
                            }
                            .accessibilityIdentifier("open-hermes-browser")
                        }
                        if workspace.supportsHermesGroups(model.target.id) {
                            Button("Group chats", systemImage: "person.2") { workspace.showSidebar(.groups) }
                        }
                        WorkspaceSearchButton()
                        Button("Open Inbox", systemImage: "tray") { workspace.showSidebar(.inbox) }
                    }
                } label: {
                    Label("Chat actions", systemImage: "ellipsis.circle")
                }
                .disabled(!chatActionsAvailable && showSideChats == nil)
                .accessibilityIdentifier("chat-actions")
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
            }
        }
        .sheet(isPresented: $pairingVoice) {
            if let voiceRemote, let remoteStore { PairNativeVoiceScreen(remote: voiceRemote, store: remoteStore) }
        }
        .sheet(isPresented: $showUsage) {
            SubscriptionUsageSheet(route: usageRoute, context: displayedContext,
                                   contextIsLastReported: chatState.context == nil)
        }
        .fullScreenCover(item: $browserHandoff, onDismiss: {
            if focusAfterHandback == model.selectedID { composerFocused = true }
            focusAfterHandback = nil
        }) { handoff in
            HermesScreen(remote: handoff.remote, credential: handoff.credential) {
                guard model.selectedID == handoff.chatID else { return }
                focusAfterHandback = handoff.chatID
                if let request = handoff.request, model.selected.permissions.contains(request),
                   let option = browserCompletion(in: request) {
                    Task { await model.answer(request, optionID: option.id) }
                }
            }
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
                landing = true
                couldNotOpen = false
                let opened = await model.openSavedChat(id)
                guard !Task.isCancelled else { return }
                couldNotOpen = !opened
            } else {
                model.selectMain()
                landing = false
                await model.showMain()
            }
            guard !Task.isCancelled else { return }
            landing = false
            visit()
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
        .task(id: disconnectedChat) {
            if let disconnectedChat { await model.open(disconnectedChat.chat) }
        }
        .onDisappear {
            workspace.leave(chatKey)
        }
    }

    private func submitDraft(_ draft: Binding<String>, attachments: Binding<[ChatAttachment]>,
                             in chat: WorkspaceChatID, queue: Bool) {
        let message = ComposerDraft(text: draft, files: attachments)
        let selected = model.selected
        guard canSubmit(in: chat.chat), message.hasContent else { return }
        viewport.jumpToLatest()
        if !selected.loaded || queue || (selected.working && !message.attachments.isEmpty) {
            if model.enqueue(message.text, attachments: message.attachments, in: chat.chat) { message.clear() }
        } else if selected.working {
            Task {
                if await model.steer(message.text, in: chat.chat) { message.clear() }
            }
        } else if message.attachments.isEmpty {
            if model.submit(message.text) { message.clear() }
        } else {
            _ = model.submit(message.text, attachments: message.attachments, onWritten: message.clear,
                             onRejected: message.restoreIfEmpty)
        }
    }

    private func canSubmit(in sessionID: String) -> Bool {
        let selected = model.selected
        guard model.selectedID == sessionID, !selected.configuring, !selected.stopping,
              !selected.steering, !selected.sendingAttachmentDraft else { return false }
        return (selected.loaded && !selected.loading) || model.canQueueWhileConnecting(in: sessionID)
    }

    private var chat: some View {
        let chatKey = self.chatKey
        let settings = isSelected ? composerSettings : ChatComposerSettings()
        let selected = chatState
        let loading = awaitingHistory
        let attachments = Binding(get: { workspace.drafts[attachments: chatKey] },
                                  set: { workspace.drafts[attachments: chatKey] = $0 })
        let canSteer = selected.canSteer && attachments.wrappedValue.isEmpty
        let submission: ChatComposer.Submission = canSteer ? .steer : selected.working ? .queue : .send
        let prompt = switch submission {
        case .send: "Message \(agentName)"
        case .steer: "Follow up"
        case .queue: "Queue a message"
        }
        let draft = Binding(get: { workspace.drafts[chatKey] }, set: { workspace.drafts[chatKey] = $0 })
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
            VStack(spacing: 0) {
                ComposerQueue(messages: selected.queuedMessages, sendingID: selected.sendingQueuedID,
                              waitingForConnection: !selected.loaded && !selected.queuePaused,
                              paused: selected.queuePaused, canResume: isSelected && selected.loaded,
                              remove: { model.removeQueuedMessage($0, in: chatKey.chat) },
                              resume: { model.resumeQueue(in: chatKey.chat) })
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
                    onOpenUsage: chatActionsAvailable ? {
                        showModelPicker = false
                        composerFocused = false
                        showUsage = true
                    } : nil,
                    ready: selected.loaded || selected.hasDisplayHistory || model.canQueueWhileConnecting(in: chatKey.chat),
                    canDictate: isSelected && selected.loaded,
                    canSubmit: canSubmit(in: chatKey.chat),
                    transcribe: dictationTranscriber,
                    submission: submission, stopping: selected.stopping,
                    stop: isSelected && selected.canStop ? { Task { await model.stop() } } : nil,
                    enqueue: canSteer ? { submitDraft(draft, attachments: attachments, in: chatKey, queue: true) } : nil
                ) {
                    submitDraft(draft, attachments: attachments, in: chatKey, queue: submission == .queue)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
        }
        .modifier(ChatModelPicker(settings: settings, composerHeight: composerHeight,
                                  chatID: chatKey.chat, isExpanded: $showModelPicker))
    }

    private func visit() {
        if chatActionsAvailable { workspace.visit(chatKey, title: title) }
    }

    private struct BrowserHandoff: Identifiable {
        let id = UUID()
        let remote: RemoteProfile
        let credential: String
        let chatID: String
        let request: PermissionRequest?
    }

    private func openBrowser(_ remote: RemoteProfile, credential: String, request: PermissionRequest? = nil) {
        composerFocused = false
        browserHandoff = BrowserHandoff(remote: remote, credential: credential, chatID: model.selectedID, request: request)
    }

    private func browserCompletion(in request: PermissionRequest) -> PermissionRequest.Option? {
        guard request.toolCallID?.hasPrefix("clarify-") == true, request.options.count == 2,
              request.options.contains(where: { $0.id == "skip" && $0.kind == "reject_once" }) else { return nil }
        return request.options.first { $0.id == "choice-0" && $0.kind == "allow_once" && $0.name == "Browser handoff complete" }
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

    private var transcript: some View {
        let chat = chatState
        let history = chat.displayTranscript
        let latestUserMessageID = history.latestUserMessageID
        let firstActiveOutputID = history.firstActiveOutputID
        let entries = history.visibleEntries(showCompletedToolCalls: showsCompletedToolCalls)
        let calls = workspace.calls.records(in: chatKey)
        var messageCount = 0
        let positions = entries.map { entry in
            if entry.isConversationMessage { messageCount += 1 }
            return messageCount
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if chat.loaded && chat.transcript.entries.isEmpty && calls.isEmpty {
                    Text("Start a conversation")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .accessibilityIdentifier("empty-chat")
                }
                ForEach(calls.filter { $0.anchor == .acpMessages(0) }) { ChatCallReceipt(record: $0) }
                ForEach(Array(zip(entries, positions)), id: \.0.id) { entry, position in
                    if entry.id == firstActiveOutputID, let startedAt = chat.turnStartedAt {
                        WorkingTurnHeader(startedAt: startedAt)
                    }
                    switch entry.content {
                    case .message(.user, let text):
                        TranscriptUserMessage(text: text, photos: entry.photos,
                                              receipt: entry.id == latestUserMessageID ? entry.receipt : nil,
                                              timestamp: entry.timestamp)
                    case .message(.assistant, let text):
                        TranscriptAssistantMessage(
                            text: text, photos: entry.photos,
                            streaming: !entry.isAssistantProgress && chat.working && !transcriptEndsWithRunningTool &&
                                chat.transcript.latestAssistantEntryID == entry.id,
                            imageLoader: chat.loaded ? { id in try await model.readGeneratedImage(id, in: chatKey.chat) } : nil,
                            openLink: { openURL($0) }, timestamp: entry.timestamp
                        )
                    case .tool(let activity):
                        toolRow(activity)
                    case .contextCompaction(let compaction):
                        ContextCompactionLine(compaction: compaction)
                    case .pairingReceipt(let name, let connected):
                        AgentPairingReceipt(name: name, connected: connected)
                    }
                    if entry.isConversationMessage {
                        ForEach(calls.filter { $0.anchor == .acpMessages(position) }) { ChatCallReceipt(record: $0) }
                    }
                }
                ForEach(calls.filter {
                    if case .acpMessages(let count) = $0.anchor { return count > messageCount }
                    return false
                }) { ChatCallReceipt(record: $0) }
                if workspace.calls.saveFailure == chatKey {
                    Text("This call couldn’t be saved on this device.").font(.footnote).foregroundStyle(.secondary)
                }
                if firstActiveOutputID == nil, let startedAt = chat.turnStartedAt {
                    WorkingTurnHeader(startedAt: startedAt)
                }
                ForEach(chat.permissions) { request in
                    permissionCard(request)
                }
                if !chat.loading, let error = chat.error {
                    Text(error).font(.footnote)
                    if !chat.loaded {
                        Button("Try again") { Task { await model.open(chatKey.chat) } }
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
                } else if chat.working && !hasVisiblePairingRequest {
                    let calls = chat.transcript.activeToolCalls
                    let current = calls.last { $0.status == nil || $0.status == "in_progress" || $0.status == "pending" }
                    LiveTurnActivity(
                        currentTool: current.map { $0.title ?? "Tool call" },
                        hasActivity: !calls.isEmpty
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(calls, id: \.id) { toolRow($0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .transcriptColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("chat-transcript")
        .transcriptViewport($viewport, chat: chatKey, composerFocused: composerFocused, showsJumpToLatest: !pickerIsOpen)
        .transcriptTimestampReveal()
    }

    private var transcriptEndsWithRunningTool: Bool {
        guard let entry = chatState.transcript.entries.last, case .tool(let tool) = entry.content else { return false }
        return tool.status == "in_progress"
    }

    private func toolRow(_ activity: ToolActivity) -> some View {
        let status = switch activity.status {
        case "pending": "Queued"
        case "in_progress": "Running"
        case "completed": "Done"
        case "failed": "Stopped"
        default: activity.status ?? "Updated"
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: activity.status == "completed" ? "checkmark" : "terminal")
                .accessibilityHidden(true)
            Text(activity.title ?? "Tool").fontWeight(.medium)
            Text("·").accessibilityHidden(true)
            Text(status)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-tool-call")
    }

    @ViewBuilder
    private func permissionCard(_ request: PermissionRequest) -> some View {
        if let invitation = HermesPairingInvitation(request), let connector = pairingConnector(for: request.id) {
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
        } else if let remote = voiceRemote, remote.canOpenHermesScreen,
                  let credential = remoteStore?.bearer(for: remote), browserCompletion(in: request) != nil {
            browserRequestCard(request, remote: remote, credential: credential)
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
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        let shape = RoundedRectangle(cornerRadius: 14)
        return VStack(alignment: .leading, spacing: 8) {
            Label("Approval requested", systemImage: "lock.shield.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.attention)
            Text(request.title).font(.subheadline).foregroundStyle(.secondary)
            actions {
                ForEach(request.options.filter { ["allow_once", "reject_once"].contains($0.kind) }) { option in
                    Button(option.name) { Task { await model.answer(request, optionID: option.id) } }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("approval-\(option.kind)")
                }
                if !request.options.contains(where: { $0.kind == "reject_once" }) {
                    Button("Cancel request") { Task { await model.answer(request, optionID: nil) } }
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(ChatTheme.surface, in: shape)
        .overlay { shape.strokeBorder(ChatTheme.border, lineWidth: 0.5) }
        .disabled(model.selected.stopping)
    }

    private func browserRequestCard(_ request: PermissionRequest, remote: RemoteProfile, credential: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Browser handoff", systemImage: "macwindow")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.attention)
            Text(request.title).font(.subheadline).foregroundStyle(.secondary)
            Button("Open Hermes browser") { openBrowser(remote, credential: credential, request: request) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("hermes-browser-request")
            Button("Skip", role: .cancel) { Task { await model.answer(request, optionID: "skip") } }
                .font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .disabled(model.selected.stopping)
    }

}

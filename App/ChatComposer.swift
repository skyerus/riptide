import RiptideCore
import SwiftUI

struct ChatComposer: View {
    enum Submission: String {
        case send = "Send"
        case steer = "Steer"
        case queue = "Queue"

        init(_ submission: FollowUpSubmission) {
            switch submission {
            case .send: self = .send
            case .steer: self = .steer
            case .queue: self = .queue
            }
        }

        var symbol: String { self == .queue ? "text.append" : "arrow.up" }
    }

    struct Mention: Identifiable {
        let handle: String
        let title: String
        var id: String { handle }
    }

    let prompt: String
    let chatID: String?
    var fieldID = "chat-composer"
    var sendID = "send-message"
    var stopID = "stop-reply"
    var stopTitle = "Stop reply"
    @Binding var draft: String
    @Binding var attachments: [ChatAttachment]
    @Binding var modelPickerVisible: Bool
    @Binding var editorFocus: Bool
    var acceptsImages = true
    var attachmentByteLimit = ChatAttachment.codexByteLimit
    var attachmentsAvailable = true
    var privateFileTransfer: PrivateFileTransfer?
    var settings = ChatComposerSettings()
    var context: ContextUsage? = nil
    var contextChat: WorkspaceChatID? = nil
    var usageRoute: ChatUsageRoute? = nil
    var onOpenUsage: (() -> Void)? = nil
    var ready = true
    var waitingForConnection = false
    let canDictate: Bool
    let canSubmit: Bool
    let transcribe: DictationTranscriber?
    var submission = Submission.send
    var retrying = false
    var stopping = false
    var stop: (() -> Void)? = nil
    var enqueue: (() -> Void)? = nil
    var followUpAlternative: ComposerAction.Alternative?
    var identifiesDictationSubmission = false
    var mentions: [Mention] = []
    var onMention: ((String) -> Void)? = nil
    var codexTools: CodexComposerTools?
    var onOpenCitationSource: ((AssistantCitation) -> Void)? = nil
    let submit: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(WorkspaceState.self) private var workspace
    @State private var showContext = false
    @State private var openUsageAfterContextDismiss = false

    private var contextModel: String? { settings.options.first { $0.category == .model }?.currentValue ?? settings.reportedModelName }
    private var displayedContext: ContextUsage? {
        context ?? contextChat.flatMap { workspace.lastReportedContext(for: $0, model: contextModel) }
    }

    var body: some View {
        let hasDraft = ComposerDraft(text: $draft, files: $attachments, tools: codexTools?.$selected).hasContent
        let compact = !hasDraft && !modelPickerVisible && !dynamicTypeSize.isAccessibilitySize
        VStack(spacing: 0) {
            if !modelPickerVisible, let error = settings.error {
                Text(error).font(.footnote).foregroundStyle(ChatTheme.warning)
                    .padding(.horizontal, ChatTheme.gutter)
            }
            if waitingForConnection && hasDraft && !modelPickerVisible {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChatTheme.attention)
                        .accessibilityHidden(true)
                    Text("Queued until connected — sends automatically")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, ChatTheme.gutter + 6)
                .padding(.bottom, 2)
                .frame(maxWidth: ChatTheme.readingWidth, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("composer-waiting-for-connection")
            }
            MessageComposer(
                focused: $editorFocus, prompt: prompt, editorIdentifier: fieldID, editorEnabled: ready,
                chatID: chatID, canDictate: canDictate, draft: $draft, attachments: $attachments,
                acceptsImages: acceptsImages, attachmentByteLimit: attachmentByteLimit, canAttach: ready && attachmentsAvailable,
                privateFileTransfer: privateFileTransfer, codexTools: codexTools,
                transcribe: transcribe,
                dismissKeyboard: {
                    editorFocus = false
                    modelPickerVisible = false
                    showContext = false
                },
                canSubmit: canSubmit,
                submitDraft: submitDraft,
                dictationSubmission: identifiesDictationSubmission ? submission : .send,
                alternative: alternative, showsAlternativeMenu: followUpAlternative != nil,
                compact: compact,
                onOpenCitationSource: onOpenCitationSource
            ) {
                contextButton
                if !compact {
                    Spacer(minLength: 4)
                }
                ChatModelControls(settings: settings, isExpanded: $modelPickerVisible, compact: compact)
                FastModeButton(settings: settings)
                if let onMention, !mentions.isEmpty {
                    Menu {
                        ForEach(mentions) { mention in
                            Button(mention.title) { onMention(mention.handle) }
                        }
                    } label: {
                        Label("Mention a bot", systemImage: "at")
                            .labelStyle(.iconOnly)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ChatTheme.muted)
                            .frame(width: 34, height: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(!ready)
                    .accessibilityIdentifier("chat-composer-mentions")
                }
            } actions: { canSend in
                actions(canSend: canSend)
            }
        }
        .onChange(of: chatID) {
            showContext = false
            openUsageAfterContextDismiss = false
            editorFocus = false
        }
        .onChange(of: modelPickerVisible) {
            if modelPickerVisible { showContext = false }
        }
        .onChange(of: showContext) { _, presented in
            if !presented, openUsageAfterContextDismiss {
                openUsageAfterContextDismiss = false
                if let onOpenUsage {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        onOpenUsage()
                    }
                }
            }
        }
        .onChange(of: context, initial: true) { recordContext() }
        .onChange(of: contextChat) { recordContext() }
        .onChange(of: contextModel) { recordContext() }
    }

    private func recordContext() {
        if let context, let contextChat {
            workspace.recordContext(context, for: contextChat, model: contextModel)
        }
    }

    private var contextButton: some View {
        let usage = displayedContext
        return Button {
            modelPickerVisible = false
            showContext = true
        } label: {
            ZStack {
                Circle().strokeBorder(ChatTheme.border, lineWidth: 1.75)
                if let usage {
                    Circle().trim(from: 0, to: usage.fraction)
                        .stroke(ChatTheme.sidebarAccent, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 16, height: 16)
            .frame(width: 30, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Context window")
        .accessibilityValue(usage.map {
            let percent = $0.fraction.formatted(.percent.precision(.fractionLength(0)))
            return context == nil ? "\(percent) used when last reported" : "\(percent) used"
        } ?? "Usage unavailable")
        .accessibilityIdentifier("context-usage")
        .popover(isPresented: $showContext, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Context window").font(.headline)
                if let current = usage {
                    Text("\(current.used.formatted()) of \(current.capacity.formatted()) tokens used")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("context-values")
                    if context == nil {
                        Text("Last reported by the agent")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("context-last-reported")
                    }
                } else {
                    Text("Token usage is unavailable for this chat.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("context-unavailable")
                }
                if let onOpenUsage {
                    Divider()
                    Button {
                        openUsageAfterContextDismiss = true
                        showContext = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "gauge.with.dots.needle.67percent")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                                .accessibilityHidden(true)
                            Text(usageRoute.map { "\($0.executorName) usage" } ?? "Subscription usage")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ChatTheme.ink)
                            Spacer(minLength: 8)
                            if let summary = usageRoute?.primaryRemainingSummary {
                                Text(summary)
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(ChatTheme.muted)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .accessibilityHidden(true)
                        }
                        .padding(.top, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("context-open-usage")
                }
            }
            .padding(16)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var alternative: ComposerAction.Alternative? {
        let option = followUpAlternative ?? enqueue.map { ComposerAction.Alternative(submission: .queue, action: $0) }
        return option.map { option in
            .init(submission: option.submission, action: { perform(option.action) })
        }
    }

    private func submitDraft() { perform(submit) }

    private func perform(_ action: () -> Void) {
        guard canSubmit, retrying || ComposerDraft(text: $draft, files: $attachments, tools: codexTools?.$selected).hasContent else { return }
        editorFocus = false
        modelPickerVisible = false
        action()
    }

    @ViewBuilder private func actions(canSend: Bool) -> some View {
        let hasSubmission = retrying || ComposerDraft(text: $draft, files: $attachments, tools: codexTools?.$selected).hasContent
        if let stop, !hasSubmission {
            ComposerAction(stopTitle, symbol: "stop.fill", disabled: stopping, action: stop)
                .accessibilityIdentifier(stopID)
        } else if hasSubmission || submission == .send {
            let send = retrying ? ("Retry send", "arrow.clockwise") : (submission.rawValue, submission.symbol)
            let disabled = !canSend && !(retrying && canSubmit)
            ComposerAction(send.0, symbol: send.1, disabled: disabled,
                           alternative: alternative, action: submitDraft)
                .accessibilityIdentifier(sendID)
        }
    }
}

struct ComposerSurface<Field: View, Attachment: View, Options: View, Actions: View>: View {
    let focused: Bool
    let showsOptions: Bool
    let compact: Bool
    private let field: Field
    private let attachment: Attachment
    private let options: Options
    private let actions: Actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(focused: Bool, showsOptions: Bool, compact: Bool, @ViewBuilder field: () -> Field,
         @ViewBuilder attachment: () -> Attachment,
         @ViewBuilder options: () -> Options, @ViewBuilder actions: () -> Actions) {
        self.focused = focused
        self.showsOptions = showsOptions
        self.compact = compact
        self.field = field()
        self.attachment = attachment()
        self.options = options()
        self.actions = actions()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 25, style: .continuous)
        let expanded = showsOptions && !compact
        let layout = expanded ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 0))
        let attachmentInset: CGFloat = 4 + 40
        layout {
            field
                .font(.body)
                .foregroundStyle(ChatTheme.ink)
                .tint(ChatTheme.accent)
                .padding(.leading, expanded ? 16 : (showsOptions ? attachmentInset + 2 : 14))
                .padding(.trailing, expanded ? 16 : 2)
                .padding(.top, expanded ? 10 : 0)
                .padding(.bottom, expanded ? 2 : 0)
                .frame(minHeight: expanded ? 34 : 44, alignment: expanded ? .topLeading : .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                if showsOptions { options }
                actions
            }
            .padding(.leading, expanded ? attachmentInset : 0)
            .padding(.trailing, 4)
        }
        .overlay(alignment: .bottomLeading) {
            // Keep picker state when the editor expands or a turn finishes.
            if showsOptions { attachment.padding(.leading, 4) }
        }
        .padding(.vertical, 3)
        .chatGlass(in: shape, focused: focused)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0), value: expanded)
        .frame(maxWidth: ChatTheme.readingWidth)
        .padding(.horizontal, ChatTheme.gutter)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }
}

extension View {
    @ViewBuilder
    func chatGlass(in shape: some InsettableShape, focused: Bool = false) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.tint(ChatTheme.background.opacity(0.30)), in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay {
                    shape.strokeBorder(focused ? ChatTheme.muted.opacity(0.5) : ChatTheme.sidebarDivider)
                        .allowsHitTesting(false)
                }
        }
    }
}

struct ComposerAction: View {
    struct Alternative {
        let submission: ChatComposer.Submission
        let action: () -> Void

        var identifier: String { submission == .queue ? "queue-follow-up" : "steer-follow-up" }

        var button: some View {
            Button(submission.rawValue, systemImage: submission.symbol, action: action)
                .accessibilityIdentifier(identifier)
        }

        @MainActor func menu(disabled: Bool) -> some View {
            Menu {
                button
            } label: {
                Label("Follow-up options", systemImage: "chevron.down")
                    .labelStyle(.iconOnly)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(disabled ? ChatTheme.muted : ChatTheme.ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(disabled)
            .accessibilityIdentifier("codex-follow-up-options")
        }
    }

    let title: String
    let symbol: String
    let disabled: Bool
    let alternative: Alternative?
    let action: () -> Void
    @State private var showingOptions = false
    @State private var heldAlternative: Alternative?

    init(_ title: String, symbol: String, disabled: Bool, alternative: Alternative? = nil,
         action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.disabled = disabled
        self.alternative = alternative
        self.action = action
    }

    var body: some View {
        button
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                guard let alternative, !disabled else { return }
                heldAlternative = alternative
                showingOptions = true
            }, including: alternative != nil && !disabled ? .all : .none)
            .popover(isPresented: $showingOptions, arrowEdge: .bottom) {
                if let heldAlternative {
                    Alternative(submission: heldAlternative.submission) {
                        showingOptions = false
                        heldAlternative.action()
                    }.button
                        .foregroundStyle(ChatTheme.ink)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .presentationCompactAdaptation(.popover)
                }
            }
            .onChange(of: showingOptions) { if !showingOptions { heldAlternative = nil } }
            .accessibilityHint(alternative.map { Text("Touch and hold for \($0.submission.rawValue).") } ?? Text(""))
            .accessibilityActions {
                if let alternative, !disabled { Button(alternative.submission.rawValue, action: alternative.action) }
            }
    }

    private var button: some View {
        Button {
            if !showingOptions { action() }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: symbol == "stop.fill" ? 11 : 16, weight: .semibold))
                .foregroundStyle(disabled ? ChatTheme.muted : ChatTheme.background)
                .frame(width: 34, height: 34)
                .background(disabled ? ChatTheme.inset : ChatTheme.sidebarAccent, in: Circle())
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(title)
    }
}

struct ComposerQueue: View {
    let messages: [QueuedChatMessage]
    let sendingID: UUID?
    var waitingForConnection = false
    let paused: Bool
    let canResume: Bool
    let remove: (UUID) -> Void
    let resume: () -> Void
    @State private var showingMessages = false

    var body: some View {
        if !messages.isEmpty {
            HStack {
                Button {
                    showingMessages = true
                } label: {
                    Label("\(messages.count) queued", systemImage: "text.append")
                        .monospacedDigit()
                }
                .accessibilityIdentifier("queued-messages")
                .popover(isPresented: $showingMessages, arrowEdge: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(messages) { message in
                                HStack(spacing: 12) {
                                    Text(message.displayText).lineLimit(3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if sendingID == message.id {
                                        ProgressView()
                                    } else {
                                        Button(role: .destructive) {
                                            remove(message.id)
                                            if messages.count == 1 { showingMessages = false }
                                        } label: {
                                            Label("Remove queued message", systemImage: "xmark")
                                                .labelStyle(.iconOnly)
                                                .frame(width: 44, height: 44)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 4)
                    }
                    .frame(width: 280)
                    .frame(height: CGFloat(min(messages.count, 4)) * 48)
                    .font(.subheadline)
                    .presentationCompactAdaptation(.popover)
                }
                if waitingForConnection {
                    Spacer(minLength: 8)
                    Text("Sends when connected").foregroundStyle(.secondary)
                        .accessibilityIdentifier("queue-waiting-for-connection")
                } else if paused {
                    Spacer(minLength: 8)
                    Button("Resume queue", action: resume).disabled(!canResume)
                }
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(ChatTheme.ink)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .chatGlass(in: Capsule())
            .frame(maxWidth: ChatTheme.readingWidth, alignment: .leading)
            .padding(.horizontal, ChatTheme.gutter)
        }
    }
}

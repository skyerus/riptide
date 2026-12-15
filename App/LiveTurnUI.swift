import RiptideCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

extension View {
    func transcriptViewport(_ viewport: Binding<TranscriptViewport>, chat: WorkspaceChatID? = nil,
                            composerFocused: Bool, shortContentAlignment: UnitPoint = .top,
                            showsJumpToLatest: Bool = true,
                            showsBuiltInJumpToLatest: Bool = true) -> some View {
        modifier(TranscriptViewportModifier(viewport: viewport, chat: chat, composerFocused: composerFocused,
                                            shortContentAlignment: shortContentAlignment,
                                            showsJumpToLatest: showsJumpToLatest && showsBuiltInJumpToLatest))
    }

    func transcriptColumn(bottomPadding: CGFloat = 20) -> some View {
        padding(.horizontal, ChatTheme.gutter)
            .padding(.top, 20)
            .padding(.bottom, bottomPadding)
            .frame(maxWidth: ChatTheme.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}

struct TranscriptUserMessage: View {
    let text: String
    var photos: [TranscriptPhoto] = []
    var receipt: MessageReceipt? = nil
    var photoClient: CodexLiveClient? = nil
    var timestamp: Date?
    var onOpenCitationSource: ((AssistantCitation) -> Void)? = nil

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            TranscriptPhotoStrip(photos: photos, photoClient: photoClient)
            if !text.isEmpty {
                let bubbleShape = UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 22,
                                                          bottomTrailingRadius: 5, topTrailingRadius: 22, style: .continuous)
                if let purchase = PurchaseApprovalSubmission.parse(text) {
                    TranscriptPurchaseApprovalBubble(submission: purchase, outgoing: true)
                } else if let action = ActionCardSubmission.parse(text) {
                    TranscriptActionCardResponseBubble(submission: action, outgoing: true)
                } else if AssistantCitation.containsCitation(text) {
                    let parsed = AssistantCitation.parseMessage(text)
                    if parsed.hasCitations {
                        CitationMessageBodyView(parsed: parsed, onOpenCitationSource: onOpenCitationSource)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(ChatTheme.bubble, in: bubbleShape)
                    } else {
                        Text(ChatLinks.styled(AttributedString(text)))
                            .textSelection(.enabled)
                            .environment(\.openURL, ChatLinks.openURL)
                            .foregroundStyle(ChatTheme.ink)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(ChatTheme.bubble, in: bubbleShape)
                    }
                } else {
                    Text(ChatLinks.styled(AttributedString(text)))
                        .textSelection(.enabled)
                        .environment(\.openURL, ChatLinks.openURL)
                        .foregroundStyle(ChatTheme.ink)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(ChatTheme.bubble, in: bubbleShape)
                }
            }
            if let receipt {
                Text(receipt.rawValue)
                    .font(.caption2)
                    .foregroundStyle(ChatTheme.muted.opacity(0.8))
                    .padding(.trailing, 8)
                    .accessibilityIdentifier("message-receipt")
            }
        }
        .padding(.leading, 48)
        .transcriptTimestamp(timestamp, outgoing: true, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct TranscriptPeerUserMessage: View {
    let sender: String
    let text: String
    var photos: [TranscriptPhoto] = []
    var photoClient: CodexLiveClient? = nil
    var showsSenderHeader: Bool = true
    var timestamp: Date?
    var onOpenCitationSource: ((AssistantCitation) -> Void)? = nil

    private var initial: String {
        sender.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showsSenderHeader {
                HStack(spacing: 6) {
                    Text(initial)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .frame(width: 18, height: 18)
                        .background(ChatTheme.raised, in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                        .accessibilityHidden(true)
                    Text(sender)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                        .accessibilityIdentifier("peer-sender-label")
                }
                .padding(.leading, 2)
            }
            TranscriptPhotoStrip(photos: photos, photoClient: photoClient)
            if !text.isEmpty {
                if let purchase = PurchaseApprovalSubmission.parse(text) {
                    TranscriptPurchaseApprovalBubble(submission: purchase, outgoing: false)
                        .accessibilityIdentifier("peer-user-message")
                } else if let action = ActionCardSubmission.parse(text) {
                    TranscriptActionCardResponseBubble(submission: action, outgoing: false)
                        .accessibilityIdentifier("peer-user-message")
                } else {
                    let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                    Group {
                        if AssistantCitation.containsCitation(text) {
                            let parsed = AssistantCitation.parseMessage(text)
                            if parsed.hasCitations {
                                CitationMessageBodyView(parsed: parsed, onOpenCitationSource: onOpenCitationSource)
                            } else {
                                Text(ChatLinks.styled(AttributedString(text)))
                                    .textSelection(.enabled)
                                    .environment(\.openURL, ChatLinks.openURL)
                                    .foregroundStyle(ChatTheme.ink)
                            }
                        } else {
                            Text(ChatLinks.styled(AttributedString(text)))
                                .textSelection(.enabled)
                                .environment(\.openURL, ChatLinks.openURL)
                                .foregroundStyle(ChatTheme.ink)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(ChatTheme.surface, in: shape)
                    .overlay {
                        shape
                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .accessibilityIdentifier("peer-user-message")
                }
            }
        }
        .padding(.trailing, 32)
        .transcriptTimestamp(timestamp, outgoing: false, alignment: .center, trailingInset: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TranscriptActionCardResponseBubble: View {
    let submission: ActionCardSubmission
    let outgoing: Bool

    private var isNegative: Bool {
        let lowered = submission.actionID.lowercased()
        return lowered == "reject" || lowered == "dismiss" || lowered == "skip" || lowered == "cancel"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let accent = isNegative ? ChatTheme.warning : ChatTheme.sidebarAccent
        let symbol = isNegative ? "xmark.circle.fill" : "checkmark.circle.fill"

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text(submission.actionLabel)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
            }
            if let submittedText = submission.submittedText {
                Text(submittedText)
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.ink.opacity(0.92))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(outgoing ? ChatTheme.bubble : ChatTheme.surface, in: shape)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("action-card-user-response")
    }
}

private struct TranscriptPurchaseApprovalBubble: View {
    let submission: PurchaseApprovalSubmission
    let outgoing: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: outgoing ? 20 : 18,
            bottomLeadingRadius: outgoing ? 20 : 18,
            bottomTrailingRadius: outgoing ? 6 : 18,
            topTrailingRadius: outgoing ? 20 : 18,
            style: .continuous
        )

        HStack(alignment: .center, spacing: 11) {
            ZStack {
                Circle()
                    .fill(ChatTheme.sidebarAccent.opacity(0.18))
                RiptideIcon(glyph: .check, size: 11, weight: 2.1)
                    .foregroundStyle(ChatTheme.sidebarAccent)
            }
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                if dynamicTypeSize.isAccessibilitySize {
                    Text("Purchase approved")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("#\(submission.verificationCode)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(ChatTheme.muted.opacity(0.85))
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Purchase approved")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(1)
                        Text("#\(submission.verificationCode)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(ChatTheme.muted.opacity(0.85))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(submission.totalDisplay)
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(ChatTheme.ink.opacity(0.92))
                        .fixedSize(horizontal: true, vertical: false)
                    Text("·")
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted.opacity(0.7))
                        .accessibilityHidden(true)
                    Text(submission.merchant)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(outgoing ? ChatTheme.bubble : ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.sidebarAccent.opacity(0.28), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Purchase approved, \(submission.totalDisplay) at \(submission.merchant), code \(submission.verificationCode)")
        .accessibilityIdentifier("purchase-approval-user-response")
    }
}

struct PurchaseApprovalWorkingCard: View {
    let submission: PurchaseApprovalSubmission
    let startedAt: Date?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.mini)
                .tint(ChatTheme.sidebarAccent)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                ActivityShimmer(
                    title: "Completing your order…",
                    baseColor: ChatTheme.ink.opacity(0.92),
                    highlightColor: ChatTheme.ink,
                    highlightTint: ChatTheme.sidebarAccent,
                    cadence: 2.6
                )
                .font(.subheadline.weight(.medium))

                HStack(spacing: 5) {
                    Text(submission.merchant)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let startedAt {
                        Text("·")
                            .foregroundStyle(ChatTheme.muted.opacity(0.7))
                            .accessibilityHidden(true)
                        TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                            Text(TurnDurationFormat.narrow(from: startedAt, to: timeline.date))
                                .monospacedDigit()
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.sidebarAccent.opacity(0.28), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Completing your order at \(submission.merchant)")
        .accessibilityIdentifier("purchase-approval-working")
    }
}

struct ContextCompactionLine: View {
    let compaction: ContextCompaction

    var body: some View {
        switch compaction.state {
        case .running(let since):
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                line("Compacting context", elapsed: timeline.date.timeIntervalSince(since), running: true)
            }
        case .completed(let elapsed):
            line("Context compacted", elapsed: elapsed, running: false)
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                Text(message.map { "Context compaction failed · \($0)" } ?? "Context compaction failed")
                    .lineLimit(2)
                    .accessibilityIdentifier("context-compaction-failed")
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(ChatTheme.warning)
        case .cancelled:
            EmptyView()
        }
    }

    private func line(_ title: String, elapsed: TimeInterval?, running: Bool) -> some View {
        let duration = elapsed.map {
            Duration.seconds(max(0, $0.rounded(.down))).formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: .narrow, fractionalPart: .hide)
            )
        }
        return HStack(spacing: 8) {
            if running {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else {
                Image(systemName: "arrow.down.right.and.arrow.up.left").accessibilityHidden(true)
            }
            Text(duration.map { "\(title) · \($0)" } ?? title)
                .monospacedDigit()
                .accessibilityIdentifier(running ? "context-compaction-running" : "context-compaction-completed")
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(ChatTheme.muted)
    }
}

extension BidirectionalCollection where Element == CodexTranscriptTurn {
    func latestUserMessageLocation(activeTurnID: String?) -> (turnID: String, messageID: String)? {
        for turn in reversed() {
            let messages = turn.visibleMessages(isActive: turn.id == activeTurnID)
            if let message = messages.last(where: { $0.role == .user && CronInvocation.parse($0.text) == nil }) {
                return (turn.id, message.id)
            }
        }
        return nil
    }
}

struct ToolCallsMenuButton: View {
    @Binding var showsCompletedCalls: Bool

    var body: some View {
        Button(showsCompletedCalls ? "Hide Tool Calls" : "Show Tool Calls", systemImage: "terminal") {
            showsCompletedCalls.toggle()
        }
        .accessibilityIdentifier("toggle-completed-tool-calls")
    }
}

struct TranscriptBottomSentinel: View {
    static let id = "riptide-transcript-bottom-sentinel"
    @Environment(\.transcriptBottomObserver) private var observer

    var body: some View {
        Color.clear
            .frame(height: 1)
            .id(Self.id)
            .accessibilityHidden(true)
            .onAppear {
                observer?.report(true)
            }
            .onDisappear {
                observer?.report(false)
            }
    }
}

@MainActor
private final class TranscriptBottomObserver: Equatable {
    var isVisible = false
    var onChange: ((Bool) -> Void)?

    func report(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        onChange?(visible)
    }

    nonisolated static func == (lhs: TranscriptBottomObserver, rhs: TranscriptBottomObserver) -> Bool {
        lhs === rhs
    }
}

private extension EnvironmentValues {
    @Entry var transcriptBottomObserver: TranscriptBottomObserver? = nil
}

struct TranscriptViewport {
    var follow = TranscriptFollow()
    private(set) var jumpRequest = 0
    private(set) var targetScrollID: String?
    private(set) var targetScrollRequest = 0

    mutating func jumpToLatest() {
        targetScrollID = nil
        follow.jumpToLatest()
        jumpRequest += 1
    }

    mutating func jumpToMessage(_ scrollID: String) {
        follow = TranscriptFollow(following: false)
        targetScrollID = scrollID
        targetScrollRequest += 1
    }
}

private struct TranscriptViewportModifier: ViewModifier {
    @Binding var viewport: TranscriptViewport
    let chat: WorkspaceChatID?
    let composerFocused: Bool
    let shortContentAlignment: UnitPoint
    let showsJumpToLatest: Bool
    @State private var fingerDown = false
    @State private var position = ScrollPosition()
    @State private var bottomObserver = TranscriptBottomObserver()
    @State private var settleTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        bottomObserver.onChange = { visible in
            if !visible && viewport.follow.canScrollAutomatically {
                scheduleBottomConvergence()
            } else if visible {
                settleTask?.cancel()
                settleTask = nil
                if viewport.follow.canScrollAutomatically {
                    position.scrollTo(edge: .bottom)
                }
            }
        }
        return content
            .environment(\.transcriptBottomObserver, bottomObserver)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(shortContentAlignment, for: .alignment)
            .scrollPosition($position)
            .onChange(of: chat, initial: true) { oldChat, newChat in
                if oldChat != newChat || viewport.targetScrollID == nil {
                    viewport.jumpToLatest()
                }
            }
            .onChange(of: composerFocused) { _, focused in
                if focused { viewport.jumpToLatest() }
            }
            .onChange(of: viewport.jumpRequest) {
                scrollToLatest()
            }
            .onChange(of: viewport.targetScrollRequest, initial: true) {
                if let target = viewport.targetScrollID {
                    settleTask?.cancel()
                    settleTask = nil
                    withAnimation(.easeInOut(duration: 0.25)) {
                        position.scrollTo(id: target, anchor: .center)
                    }
                }
            }
            .background {
                TranscriptAppearanceObserver {
                    if viewport.follow.canScrollAutomatically {
                        scrollToLatest()
                    }
                }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
            .onScrollGeometryChange(for: TranscriptScrollMetrics.self, of: Self.metrics) { previous, layout in
                var next = viewport.follow
                next.geometryChanged(nearBottom: layout.atLatest)
                if next != viewport.follow {
                    viewport.follow = next
                }
                if next.canScrollAutomatically,
                   layout.needsBottomSync(after: previous, bottomSentinelVisible: bottomObserver.isVisible) {
                    let shrank = layout.latestOffset < previous.latestOffset - 1
                    scrollToLatest(forceSentinel: layout.overshot || shrank)
                }
            }
            .onScrollPhaseChange { _, phase, context in
                let scrolling = phase == .interacting || phase == .decelerating
                let interaction: TranscriptFollow.Interaction = scrolling ? .scrolling : fingerDown ? .touching : .idle
                let previous = viewport.follow.interaction
                let geometry = context.geometry
                var next = viewport.follow
                next.phaseChanged(interaction, nearBottom: Self.metrics(geometry).atLatest)
                if next != viewport.follow {
                    viewport.follow = next
                }
                if scrolling {
                    settleTask?.cancel()
                    settleTask = nil
                }
                if previous == .scrolling && next.canScrollAutomatically {
                    scrollToLatest()
                }
            }
            .contentShape(Rectangle())
            .gesture(TranscriptContact { down in
                fingerDown = down
                if down {
                    settleTask?.cancel()
                    settleTask = nil
                }
                guard viewport.follow.interaction != .scrolling else { return }
                viewport.follow.phaseChanged(down ? .touching : .idle, nearBottom: false)
                if down {
                    position = ScrollPosition()
                } else if viewport.follow.canScrollAutomatically {
                    scrollToLatest()
                }
            })
            .overlay(alignment: .bottomTrailing) {
                if showsJumpToLatest && !viewport.follow.following {
                    JumpToLatest { viewport.jumpToLatest() }
                        .padding(.trailing, ChatTheme.gutter).padding(.bottom, 6)
                }
            }
            .onDisappear {
                settleTask?.cancel()
                settleTask = nil
                bottomObserver.onChange = nil
            }
    }

    private func scrollToLatest(forceSentinel: Bool = false) {
        if forceSentinel || !bottomObserver.isVisible {
            position.scrollTo(id: TranscriptBottomSentinel.id, anchor: .bottom)
            if !bottomObserver.isVisible {
                scheduleBottomConvergence()
            }
        } else {
            // The edge follows the transcript's layout when sending changes both the composer and the content.
            position.scrollTo(edge: .bottom)
        }
    }

    private func scheduleBottomConvergence() {
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor in
            defer { settleTask = nil }
            // LazyVStack can pause mid-collapse when estimated heights shrink after load;
            // re-anchor until the real bottom sentinel enters the viewport.
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, viewport.follow.canScrollAutomatically, !bottomObserver.isVisible else { return }
                position.scrollTo(id: TranscriptBottomSentinel.id, anchor: .bottom)
            }
        }
    }

    private nonisolated static func metrics(_ geometry: ScrollGeometry) -> TranscriptScrollMetrics {
        // The container already excludes the space reserved by the scroll insets.
        TranscriptScrollMetrics(
            contentHeight: geometry.contentSize.height,
            containerHeight: geometry.containerSize.height,
            contentOffsetY: geometry.contentOffset.y,
            topInset: geometry.contentInsets.top
        )
    }
}

private struct TranscriptAppearanceObserver: UIViewControllerRepresentable {
    // Navigation can reset the scroll view after SwiftUI's onAppear on iOS 26.
    let didAppear: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.didAppear = didAppear
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.didAppear = didAppear
    }

    final class Controller: UIViewController {
        var didAppear: (() -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            didAppear?()
        }
    }
}

private struct TranscriptContact: UIGestureRecognizerRepresentable {
    let changed: (Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> ContactRecognizer {
        let recognizer = ContactRecognizer()
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: ContactRecognizer, context: Context) {
        switch recognizer.state {
        case .began: changed(true)
        case .ended, .cancelled, .failed: changed(false)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UIControl || current is WKWebView { return false }
                view = current.superview
            }
            return true
        }
    }

    final class ContactRecognizer: UIGestureRecognizer {
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if state == .possible { state = .began }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            if numberOfTouches <= touches.count { state = .ended }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .cancelled }
        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    }
}

struct WorkingTurnHeader: View {
    let startedAt: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                let elapsed = Duration.seconds(max(0, timeline.date.timeIntervalSince(startedAt).rounded(.down)))
                Text("Working for \(elapsed, format: .units(allowed: [.hours, .minutes, .seconds], width: .narrow))")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityIdentifier("turn-working")
            }
            Divider()
                .overlay(ChatTheme.border)
                .accessibilityHidden(true)
        }
    }
}

struct LiveTurnActivity<Details: View>: View {
    let currentTool: String?
    let hasActivity: Bool
    @ViewBuilder let details: () -> Details
    @State private var expanded = false

    var body: some View {
        let title = currentTool ?? "Thinking"
        VStack(alignment: .leading, spacing: 4) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    ActivityShimmer(title: title)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .font(.subheadline)
                .foregroundStyle(ChatTheme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hides turn activity" : "Shows turn activity")
            .accessibilityIdentifier("live-turn-activity")
            if expanded {
                if hasActivity {
                    details()
                        .padding(.leading, 12)
                } else {
                    Text("No tool calls yet")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .padding(.leading, 12)
                }
            }
        }
    }
}

struct ActivityShimmer: View {
    let title: String
    var baseColor: Color? = nil
    var highlightColor: Color = ChatTheme.ink
    var highlightTint: Color? = nil
    var cadence: TimeInterval = 4.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var began = Date.now

    var body: some View {
        let baseText = Text(title).lineLimit(1)
        Group {
            if let baseColor {
                baseText.foregroundStyle(baseColor)
            } else {
                baseText
            }
        }
        .overlay {
            if !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(began) - 0.6)
                    let sweep = min(1, elapsed.truncatingRemainder(dividingBy: max(1.2, cadence)))
                    let center = -0.3 + 1.6 * sweep
                    LinearGradient(
                        colors: gradientColors,
                        startPoint: UnitPoint(x: center - 0.24, y: 0.5),
                        endPoint: UnitPoint(x: center + 0.24, y: 0.5)
                    )
                }
                .mask { Text(title).lineLimit(1) }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
        }
        .onChange(of: title) { began = .now }
    }

    private var gradientColors: [Color] {
        if let highlightTint {
            return [.clear, highlightTint.opacity(0.65), highlightColor, highlightTint.opacity(0.65), .clear]
        }
        return [.clear, highlightColor, .clear]
    }
}

enum TurnDurationFormat {
    static func narrow(from start: Date, to now: Date) -> String {
        let elapsed = Duration.seconds(max(0, now.timeIntervalSince(start).rounded(.down)))
        return elapsed.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }
}

struct JumpToLatest: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label("Latest", systemImage: "arrow.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ChatTheme.ink)
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .background(ChatTheme.raised, in: Capsule())
                .overlay { Capsule().strokeBorder(ChatTheme.border).allowsHitTesting(false) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to latest message")
        .accessibilityIdentifier("jump-to-latest")
    }
}

struct TurnPlanCard: View {
    let steps: [TurnPlanStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Plan")
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                Label(step.text, systemImage: step.state == .completed ? "checkmark.circle.fill"
                      : step.state == .inProgress ? "circle.lefthalf.filled" : "circle")
                    .font(.subheadline)
                    .foregroundStyle(step.state == .inProgress ? ChatTheme.sidebarAccent : ChatTheme.muted)
                    .accessibilityValue(step.state == .completed ? "Complete" : step.state == .inProgress ? "In progress" : "Pending")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct CodexActivityList: View {
    let items: [CodexWorkItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                if item.detail.count > 220 || item.detail.split(separator: "\n").count > 4 {
                    DisclosureGroup {
                        detail(item).padding(.top, 4)
                    } label: {
                        heading(item)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        heading(item)
                        if !item.detail.isEmpty { detail(item) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("codex-activity")
    }

    private func heading(_ item: CodexWorkItem) -> some View {
        Label(item.title, systemImage: symbol(for: item))
            .font(.footnote.weight(.semibold))
            .foregroundStyle(item.state == .failed ? ChatTheme.warning : ChatTheme.ink)
            .accessibilityValue(item.state.rawValue)
    }

    private func detail(_ item: CodexWorkItem) -> some View {
        Text(item.detail)
            .font(item.kind == .command ? .system(.caption, design: .monospaced) : .caption)
            .foregroundStyle(ChatTheme.muted)
            .textSelection(.enabled)
    }

    private func symbol(for item: CodexWorkItem) -> String {
        switch item.state {
        case .finished: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .running:
            switch item.kind {
            case .command: "terminal"
            case .changes: "doc.badge.plus"
            case .tool: "wrench"
            case .search: "magnifyingglass"
            case .planning: "list.bullet"
            case .summary: "text.alignleft"
            }
        }
    }
}

struct CollapsibleWorkLogGroup: View {
    let tools: [ToolActivity]
    let isWorking: Bool
    @State private var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(tools: [ToolActivity], isWorking: Bool = false, defaultExpanded: Bool = false) {
        self.tools = tools
        self.isWorking = isWorking
        _expanded = State(initialValue: defaultExpanded)
    }

    private var activeTool: ToolActivity? {
        tools.last { $0.status == "in_progress" || $0.status == nil }
            ?? tools.last { $0.status == "pending" }
    }

    private var hasFailure: Bool {
        tools.contains { $0.status == "failed" }
    }

    private var summaryTitle: String {
        if isWorking {
            if let runningTitle = activeTool?.displayTitle,
               !runningTitle.isEmpty {
                return runningTitle
            }
            return tools.isEmpty ? "Working…" : usedToolsLabel
        }
        return usedToolsLabel
    }

    private var usedToolsLabel: String {
        tools.count == 1 ? "Used 1 tool" : "Used \(tools.count) tools"
    }

    var body: some View {
        if !tools.isEmpty || isWorking {
            VStack(alignment: .leading, spacing: 8) {
                disclosurePill
                if expanded {
                    expandedCard
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var stepSummary: String {
        let count = max(1, tools.count)
        let noun = count == 1 ? "step" : "steps"
        return isWorking ? "Working · \(count) \(noun)" : "\(count) \(noun)"
    }

    private var disclosurePill: some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                expanded.toggle()
            }
        } label: {
            if isWorking {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(ChatTheme.sidebarAccent)
                        .frame(width: 18, height: 18)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        ActivityShimmer(
                            title: summaryTitle,
                            baseColor: ChatTheme.ink.opacity(0.92),
                            highlightColor: ChatTheme.ink,
                            highlightTint: ChatTheme.sidebarAccent,
                            cadence: 2.8
                        )
                        .font(.subheadline.weight(.medium))

                        HStack(spacing: 4) {
                            Text(stepSummary)
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                                .monospacedDigit()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(ChatTheme.muted.opacity(0.75))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                                .accessibilityHidden(true)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                HStack(spacing: 6) {
                    if hasFailure {
                        Image(systemName: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(ChatTheme.warning)
                            .accessibilityHidden(true)
                    }
                    Text(summaryTitle)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ChatTheme.muted.opacity(0.7))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(summaryTitle)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint(expanded ? "Hides tool activity" : "Shows tool activity")
        .accessibilityIdentifier("collapsible-work-log-group")
    }

    private var expandedCard: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            if tools.isEmpty {
                Text("No tool calls yet")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(tools.enumerated()), id: \.element.id) { index, tool in
                    if index > 0 {
                        Divider()
                            .overlay(ChatTheme.sidebarDivider)
                            .padding(.leading, 38)
                            .accessibilityHidden(true)
                    }
                    toolRow(tool)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .clipShape(shape)
        .accessibilityIdentifier("collapsible-work-log-list")
    }

    private func toolRow(_ tool: ToolActivity) -> some View {
        let status = statusLabel(for: tool)
        return HStack(alignment: .center, spacing: 8) {
            statusIcon(for: tool)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)

            Text(tool.displayTitle ?? "Tool")
                .font(.footnote.weight(.medium))
                .foregroundStyle(tool.status == "failed" ? ChatTheme.warning : ChatTheme.ink)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(status)
                .font(.caption2.weight(.medium))
                .foregroundStyle(statusColor(for: tool))
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-tool-call")
    }

    @ViewBuilder
    private func statusIcon(for tool: ToolActivity) -> some View {
        switch tool.status {
        case "completed":
            Image(systemName: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
        case "failed":
            Image(systemName: "xmark.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.warning)
        case "pending":
            Image(systemName: "clock")
                .font(.caption.weight(.medium))
                .foregroundStyle(ChatTheme.attention)
        case "in_progress":
            ProgressView()
                .controlSize(.mini)
                .tint(ChatTheme.sidebarAccent)
        case nil:
            if isWorking {
                ProgressView()
                    .controlSize(.mini)
                    .tint(ChatTheme.sidebarAccent)
            } else {
                Image(systemName: "terminal")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }
        default:
            Image(systemName: "terminal")
                .font(.caption.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private func statusLabel(for tool: ToolActivity) -> String {
        switch tool.status {
        case "pending": "Queued"
        case "in_progress": "Running"
        case "completed": "Done"
        case "failed": "Failed"
        case nil: isWorking ? "Running" : "Updated"
        case let other?: other.capitalized
        }
    }

    private func statusColor(for tool: ToolActivity) -> Color {
        switch tool.status {
        case "completed": ChatTheme.sidebarAccent
        case "failed": ChatTheme.warning
        case "pending": ChatTheme.attention
        case "in_progress": ChatTheme.sidebarAccent
        default: ChatTheme.muted
        }
    }
}

struct ThreadStatusPill: View {
    enum Kind: Equatable, Sendable {
        case approval
        case input
        case working(Date?)
        case done
        case queued(Int)
        case connecting
        case reconnecting
        case offline
        case failed
    }

    let kind: Kind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            icon
            label
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(foregroundColor)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(backgroundColor, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(borderColor, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("thread-status-pill")
    }

    @ViewBuilder
    private var icon: some View {
        switch kind {
        case .approval:
            RiptideIcon(glyph: .shield, size: 11, weight: 1.7)
        case .input:
            RiptideIcon(glyph: .compose, size: 11, weight: 1.7)
        case .working:
            workingDot
        case .done:
            RiptideIcon(glyph: .check, size: 11, weight: 1.8)
        case .queued:
            Image(systemName: "text.append")
                .foregroundStyle(ChatTheme.sidebarAccent)
                .accessibilityHidden(true)
        case .connecting:
            ProgressView()
                .controlSize(.mini)
                .tint(ChatTheme.muted)
                .accessibilityHidden(true)
        case .reconnecting:
            ProgressView()
                .controlSize(.mini)
                .tint(ChatTheme.attention)
                .accessibilityHidden(true)
        case .offline:
            Image(systemName: "wifi.slash")
                .accessibilityHidden(true)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var workingDot: some View {
        let dot = Circle()
            .fill(ChatTheme.sidebarAccent)
            .frame(width: 6, height: 6)
        Group {
            if reduceMotion {
                dot
            } else {
                dot.phaseAnimator([false, true]) { content, dim in
                    content.opacity(dim ? 0.35 : 1)
                } animation: { _ in
                    .easeInOut(duration: 0.85)
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var label: some View {
        switch kind {
        case .approval:
            Text("Approval")
        case .input:
            Text("Input needed")
        case .working(let startedAt):
            if let startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                    Text("Working · \(TurnDurationFormat.narrow(from: startedAt, to: timeline.date))")
                        .monospacedDigit()
                }
            } else {
                Text("Working")
            }
        case .done:
            Text("Done")
        case .queued(let count):
            Text("\(count) queued")
                .monospacedDigit()
        case .connecting:
            Text("Connecting")
        case .reconnecting:
            Text("Reconnecting")
        case .offline:
            Text("Offline")
        case .failed:
            Text("Failed")
        }
    }

    private var foregroundColor: Color {
        switch kind {
        case .approval, .input, .reconnecting:
            ChatTheme.attention
        case .working, .done:
            ChatTheme.sidebarAccent
        case .queued:
            ChatTheme.ink
        case .connecting, .offline:
            ChatTheme.muted
        case .failed:
            ChatTheme.warning
        }
    }

    private var backgroundColor: Color {
        switch kind {
        case .approval, .input, .reconnecting:
            ChatTheme.attention.opacity(0.14)
        case .working, .done:
            ChatTheme.sidebarAccent.opacity(0.14)
        case .queued:
            ChatTheme.raised
        case .connecting, .offline:
            ChatTheme.inset
        case .failed:
            ChatTheme.warning.opacity(0.14)
        }
    }

    private var borderColor: Color {
        switch kind {
        case .approval, .input, .reconnecting:
            ChatTheme.attention.opacity(0.30)
        case .working, .done:
            ChatTheme.sidebarAccent.opacity(0.30)
        case .queued, .connecting, .offline:
            ChatTheme.border
        case .failed:
            ChatTheme.warning.opacity(0.32)
        }
    }
}

import SwiftUI

enum FloatingTurnStatus: Equatable, Sendable {
    case working(label: String, startedAt: Date?)
    case syncing(label: String)
    case reconnecting(label: String, retryable: Bool)
    case offline(label: String)

    fileprivate var isWorking: Bool {
        if case .working = self { return true }
        return false
    }

    fileprivate var isSyncing: Bool {
        if case .syncing = self { return true }
        return false
    }

    fileprivate var showsRetryAction: Bool {
        switch self {
        case .reconnecting(_, let retryable):
            retryable
        case .offline:
            true
        case .working, .syncing:
            false
        }
    }

    fileprivate var accessibilityLabel: String {
        switch self {
        case .working(let label, _):
            label.isEmpty ? "Working" : label
        case .syncing(let label):
            label.isEmpty ? "Syncing" : label
        case .reconnecting(let label, _):
            label.isEmpty ? "Reconnecting" : label
        case .offline(let label):
            label.isEmpty ? "Offline" : label
        }
    }
}

struct FloatingWorkingControl: View {
    private static let syncingShowDelay: Duration = .milliseconds(800)
    private static let controlHeight: CGFloat = 38

    let status: FloatingTurnStatus?
    var queuedCount: Int = 0
    let showScrollToEnd: Bool
    var onRetryConnection: (() -> Void)? = nil
    var onOpenQueue: (() -> Void)? = nil
    let onScrollToEnd: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var syncingRevealed = false

    private var isSyncing: Bool {
        status?.isSyncing == true
    }

    private var visibleStatus: FloatingTurnStatus? {
        guard let status else { return nil }
        if status.isSyncing {
            return syncingRevealed ? status : nil
        }
        return status
    }

    private var hasCapsule: Bool {
        visibleStatus != nil || queuedCount > 0
    }

    private var hasAnyControl: Bool {
        hasCapsule || showScrollToEnd
    }

    private var motionAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.24)
    }

    var body: some View {
        Group {
            if hasAnyControl {
                HStack(spacing: 10) {
                    if hasCapsule {
                        capsuleView
                            .transition(capsuleTransition)
                    }
                    if showScrollToEnd {
                        scrollToEndButton
                            .transition(scrollButtonTransition)
                    }
                }
                .padding(.horizontal, ChatTheme.gutter)
                .frame(maxWidth: ChatTheme.readingWidth)
                .animation(motionAnimation, value: showScrollToEnd)
                .animation(motionAnimation, value: visibleStatus)
                .animation(motionAnimation, value: queuedCount > 0)
            }
        }
        .task(id: isSyncing) {
            guard isSyncing else {
                syncingRevealed = false
                return
            }

            do {
                try await Task.sleep(for: Self.syncingShowDelay)
            } catch {
                return
            }

            guard !Task.isCancelled, isSyncing else { return }
            withAnimation(motionAnimation) {
                syncingRevealed = true
            }
        }
    }

    private var capsuleTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .opacity.combined(with: .scale(scale: 0.94))
    }

    private var scrollButtonTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: 0.72).combined(with: .opacity)
    }

    private var capsuleView: some View {
        HStack(spacing: 0) {
            if let activeStatus = visibleStatus {
                statusSegment(activeStatus)
            }
            if queuedCount > 0 {
                if visibleStatus != nil {
                    segmentDivider
                }
                queuedSegment
            }
        }
        .frame(minHeight: Self.controlHeight)
        .chatGlass(in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("floating-working-capsule")
    }

    private var segmentDivider: some View {
        Rectangle()
            .fill(ChatTheme.border)
            .frame(width: 1, height: 16)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func statusSegment(_ status: FloatingTurnStatus) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                switch status {
                case .working(let label, let startedAt):
                    WorkingPulseIndicator()
                    ActivityShimmer(
                        title: label.isEmpty ? "Working…" : label,
                        baseColor: ChatTheme.muted,
                        highlightColor: ChatTheme.ink,
                        highlightTint: ChatTheme.sidebarAccent,
                        cadence: 2.6
                    )
                    .font(.caption.weight(.medium))
                    if let startedAt {
                        TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                            Text(TurnDurationFormat.narrow(from: startedAt, to: timeline.date))
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(ChatTheme.muted)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                case .syncing(let label):
                    ProgressView()
                        .controlSize(.mini)
                        .tint(ChatTheme.muted)
                        .accessibilityHidden(true)
                    Text(label.isEmpty ? "Syncing…" : label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)

                case .reconnecting(let label, let retryable):
                    if retryable {
                        Image(systemName: "wifi.slash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.attention)
                            .accessibilityHidden(true)
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(ChatTheme.attention)
                            .accessibilityHidden(true)
                    }
                    Text(label.isEmpty ? "Reconnecting…" : label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)

                case .offline(let label):
                    Image(systemName: "wifi.slash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.warning)
                        .accessibilityHidden(true)
                    Text(label.isEmpty ? "Offline" : label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 13)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(status.accessibilityLabel)
            .accessibilityIdentifier(status.isWorking ? "turn-working" : "floating-status-segment")

            if status.showsRetryAction, let onRetryConnection {
                segmentDivider
                Button(action: onRetryConnection) {
                    Text("Retry")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Self.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry connection")
                .accessibilityIdentifier("floating-retry-connection")
            }
        }
    }

    @ViewBuilder
    private var queuedSegment: some View {
        let label = HStack(spacing: 5) {
            Image(systemName: "text.append")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .accessibilityHidden(true)
            Text("\(queuedCount) queued")
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(ChatTheme.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: Self.controlHeight)

        if let onOpenQueue {
            Button(action: onOpenQueue) {
                label.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(queuedCount == 1 ? "Open queue, 1 message" : "Open queue, \(queuedCount) messages")
            .accessibilityHint("Opens queued messages")
            .accessibilityIdentifier("floating-queued-badge")
        } else {
            label
                .accessibilityElement(children: .combine)
                .accessibilityLabel(queuedCount == 1 ? "1 queued message" : "\(queuedCount) queued messages")
                .accessibilityIdentifier("floating-queued-badge")
        }
    }

    private var scrollToEndButton: some View {
        Button(action: onScrollToEnd) {
            Image(systemName: "arrow.down")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ChatTheme.ink)
                .frame(width: Self.controlHeight, height: Self.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .chatGlass(in: Circle())
        .overlay {
            Circle()
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityLabel("Jump to latest message")
        .accessibilityIdentifier("jump-to-latest")
    }
}

private struct WorkingPulseIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .fill(ChatTheme.sidebarAccent.opacity(0.32))
                    .frame(width: 11, height: 11)
                    .phaseAnimator([false, true]) { content, expanded in
                        content
                            .scaleEffect(expanded ? 1.25 : 0.72)
                            .opacity(expanded ? 0.15 : 0.55)
                    } animation: { _ in
                        .easeInOut(duration: 1.05)
                    }
            }
            Circle()
                .fill(ChatTheme.sidebarAccent)
                .frame(width: 6.5, height: 6.5)
        }
        .frame(width: 11, height: 11)
        .accessibilityHidden(true)
    }
}

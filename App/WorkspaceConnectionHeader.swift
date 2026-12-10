import SwiftUI

enum HeaderConnectionStatus: Equatable, Hashable, Sendable {
    case connected
    case connecting
    case reconnecting
    case offline(String?)

    var isConnected: Bool {
        self == .connected
    }

    var showsProgress: Bool {
        switch self {
        case .connecting, .reconnecting:
            true
        case .connected, .offline:
            false
        }
    }

    var statusLabel: String {
        switch self {
        case .connected:
            "Connected"
        case .connecting:
            "Connecting…"
        case .reconnecting:
            "Reconnecting…"
        case .offline(let detail):
            if let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                trimmed
            } else {
                "Offline"
            }
        }
    }
}

struct ConnectionStatusDot: View {
    let status: HeaderConnectionStatus
    var size: CGFloat = 7

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let dot = Circle()
            .fill(dotColor)
            .frame(width: size, height: size)

        Group {
            if status.showsProgress && !reduceMotion {
                dot.phaseAnimator([false, true]) { content, dim in
                    content
                        .opacity(dim ? 0.35 : 1)
                        .scaleEffect(dim ? 0.85 : 1)
                } animation: { _ in
                    .easeInOut(duration: 0.9)
                }
            } else {
                dot
            }
        }
        .accessibilityLabel(status.statusLabel)
        .accessibilityIdentifier("connection-status-dot")
    }

    private var dotColor: Color {
        switch status {
        case .connected:
            ChatTheme.sidebarAccent
        case .connecting, .reconnecting:
            ChatTheme.attention
        case .offline:
            ChatTheme.warning.opacity(0.85)
        }
    }
}

struct WorkspaceConnectionHeader: View {
    private static let statusShowDelay: Duration = .milliseconds(800)

    let title: String
    var subtitle: String? = nil
    let status: HeaderConnectionStatus
    var centered: Bool = false
    var onTapStatus: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingStatus = false

    private var isDegraded: Bool {
        !status.isConnected
    }

    var body: some View {
        ZStack(alignment: centered ? .center : .leading) {
            if showingStatus && isDegraded {
                statusPill
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            } else {
                brandHeader
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showingStatus)
        .task(id: isDegraded) {
            if !isDegraded {
                if showingStatus {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        showingStatus = false
                    }
                }
                return
            }

            do {
                try await Task.sleep(for: Self.statusShowDelay)
            } catch {
                return
            }

            guard !Task.isCancelled, isDegraded else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                showingStatus = true
            }
        }
        .accessibilityIdentifier("workspace-connection-header")
    }

    private var brandHeader: some View {
        VStack(alignment: centered ? .center : .leading, spacing: 1) {
            HStack(spacing: 9) {
                RiptideBrandMark(size: 16, color: ChatTheme.sidebarAccent)
                Text(title)
                    .font(.title3.weight(.medium))
                    .tracking(-0.3)
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(1)
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(1)
                    .padding(.leading, centered ? 0 : 25)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(subtitle ?? "")
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var statusPill: some View {
        let label = HStack(spacing: 6) {
            if status.showsProgress {
                ProgressView()
                    .controlSize(.mini)
                    .tint(ChatTheme.attention)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "wifi.slash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChatTheme.warning)
                    .accessibilityHidden(true)
            }
            Text(status.statusLabel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(status.showsProgress ? ChatTheme.ink : ChatTheme.warning)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .frame(minHeight: 30)
        .background(ChatTheme.surface, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(status.showsProgress ? ChatTheme.border : ChatTheme.warning.opacity(0.35), lineWidth: 0.5)
                .allowsHitTesting(false)
        }

        if let onTapStatus {
            Button(action: onTapStatus) {
                label
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(status.statusLabel)
            .accessibilityHint("Opens connection status")
            .accessibilityIdentifier("workspace-connection-status-pill")
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(status.statusLabel)
                .accessibilityIdentifier("workspace-connection-status-pill")
        }
    }
}

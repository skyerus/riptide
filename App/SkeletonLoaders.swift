import SwiftUI

enum SkeletonSurfaceStyle: Sendable {
    case moonpool
    case dark
}

struct SkeletonPulseModifier: ViewModifier {
    var active: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active && !reduceMotion && MoonpoolClock.shared.motion {
            content.phaseAnimator([true, false]) { view, bright in
                view.opacity(bright ? 1 : 0.56)
            } animation: { _ in
                .easeInOut(duration: 1.15)
            }
        } else {
            content
        }
    }
}

extension View {
    func skeletonPulse(_ active: Bool = true) -> some View {
        modifier(SkeletonPulseModifier(active: active))
    }
}

/// Smooth left-to-right diagonal light sweep rendered on the GPU via `phaseAnimator`.
private struct SkeletonSheen: View {
    let style: SkeletonSurfaceStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var highlight: Color {
        switch style {
        case .moonpool:
            ChatTheme.light.isLight ? Color.white.opacity(0.45) : ChatTheme.ink.opacity(0.085)
        case .dark:
            Color.white.opacity(0.11)
        }
    }

    var body: some View {
        if !reduceMotion && MoonpoolClock.shared.motion {
            GeometryReader { proxy in
                let width = max(proxy.size.width, 72)
                let bandWidth = max(width * 0.72, 96)
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: highlight.opacity(0.35), location: 0.28),
                        .init(color: highlight, location: 0.5),
                        .init(color: highlight.opacity(0.35), location: 0.72),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: bandWidth, height: max(proxy.size.height, 1))
                .phaseAnimator([false, true]) { view, swept in
                    view.offset(x: swept ? width + bandWidth : -bandWidth)
                } animation: { swept in
                    swept ? .easeInOut(duration: 1.45) : .linear(duration: 0.001)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct SkeletonBlock: View {
    var cornerRadius: CGFloat = 12
    var style: SkeletonSurfaceStyle = .moonpool
    var elevated: Bool = true
    var showBorder: Bool = false
    var shimmer: Bool = true

    private var fillColor: Color {
        switch style {
        case .moonpool:
            elevated ? ChatTheme.raised : ChatTheme.inset
        case .dark:
            elevated ? Color.white.opacity(0.09) : Color.white.opacity(0.055)
        }
    }

    private var borderColor: Color {
        switch style {
        case .moonpool:
            ChatTheme.border
        case .dark:
            Color.white.opacity(0.12)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(fillColor)
            .overlay {
                if shimmer {
                    SkeletonSheen(style: style)
                        .clipShape(shape)
                }
            }
            .overlay {
                if showBorder {
                    shape
                        .strokeBorder(borderColor, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct SkeletonLine: View {
    var width: CGFloat? = nil
    var height: CGFloat = 10
    var style: SkeletonSurfaceStyle = .moonpool
    var elevated: Bool = false

    private var fillColor: Color {
        switch style {
        case .moonpool:
            elevated ? ChatTheme.raised : ChatTheme.ink.opacity(ChatTheme.light.isLight ? 0.065 : 0.08)
        case .dark:
            elevated ? Color.white.opacity(0.14) : Color.white.opacity(0.085)
        }
    }

    var body: some View {
        Capsule(style: .continuous)
            .fill(fillColor)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}

struct SkeletonCircle: View {
    let diameter: CGFloat
    var style: SkeletonSurfaceStyle = .moonpool
    var elevated: Bool = true

    private var fillColor: Color {
        switch style {
        case .moonpool:
            elevated ? ChatTheme.raised : ChatTheme.inset
        case .dark:
            elevated ? Color.white.opacity(0.12) : Color.white.opacity(0.08)
        }
    }

    var body: some View {
        Circle()
            .fill(fillColor)
            .frame(width: diameter, height: diameter)
    }
}

/// Shimmering image placeholder for chat photos, thumbnails, card previews, and lightboxes.
struct SkeletonImage: View {
    var cornerRadius: CGFloat = 18
    var style: SkeletonSurfaceStyle = .moonpool
    var symbol: String? = "photo"
    var symbolSize: CGFloat = 22
    var showBorder: Bool = true

    private var symbolColor: Color {
        switch style {
        case .moonpool:
            ChatTheme.muted.opacity(0.36)
        case .dark:
            Color.white.opacity(0.28)
        }
    }

    var body: some View {
        ZStack {
            SkeletonBlock(
                cornerRadius: cornerRadius,
                style: style,
                elevated: true,
                showBorder: showBorder,
                shimmer: true
            )
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: symbolSize, weight: .light))
                    .foregroundStyle(symbolColor)
                    .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Shimmering stage placeholder for inline demo HTML / SVG / video artifacts.
struct SkeletonMediaStage: View {
    let symbol: String
    var label: String? = nil

    var body: some View {
        ZStack {
            SkeletonBlock(
                cornerRadius: 0,
                style: .dark,
                elevated: false,
                showBorder: false,
                shimmer: true
            )
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.07))
                        .frame(width: 48, height: 48)
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
                if label != nil {
                    SkeletonLine(width: 96, height: 8, style: .dark, elevated: true)
                }
            }
            .skeletonPulse()
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? "Loading preview")
    }
}

/// Minimal connected-node wireframe skeleton for Mermaid diagram rendering.
struct DiagramSkeleton: View {
    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                SkeletonBlock(cornerRadius: 8, elevated: true, showBorder: true)
                    .frame(width: 82, height: 30)
                SkeletonLine(width: 22, height: 2, elevated: true)
                SkeletonBlock(cornerRadius: 8, elevated: true, showBorder: true)
                    .frame(width: 96, height: 30)
            }
            SkeletonLine(width: 2, height: 16, elevated: true)
            SkeletonBlock(cornerRadius: 8, elevated: true, showBorder: true)
                .frame(width: 118, height: 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 16)
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Rendering diagram")
        .accessibilityIdentifier("diagram-skeleton")
    }
}

/// Skeleton matching PurchaseApprovalCard's checkout screenshot, item rows, and total row.
struct PurchaseApprovalSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SkeletonImage(cornerRadius: 14, symbol: "bag", symbolSize: 20)
                .frame(maxWidth: .infinity)
                .frame(height: 136)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    SkeletonLine(width: 158, height: 11, elevated: true)
                    Spacer()
                    SkeletonLine(width: 48, height: 11, elevated: false)
                }
                HStack(spacing: 12) {
                    SkeletonLine(width: 124, height: 11, elevated: true)
                    Spacer()
                    SkeletonLine(width: 42, height: 11, elevated: false)
                }
            }

            HStack(spacing: 12) {
                SkeletonLine(width: 44, height: 11, elevated: false)
                Spacer()
                SkeletonLine(width: 72, height: 16, elevated: true)
            }
            .padding(.top, 2)
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading verified order")
        .accessibilityIdentifier("purchase-approval-skeleton")
    }
}

/// Skeleton matching SignetConnectCard's 44pt capsule CTA button.
struct SignetConnectActionSkeleton: View {
    var body: some View {
        SkeletonBlock(cornerRadius: 22, elevated: true, showBorder: false, shimmer: true)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Checking Agent Signet")
            .accessibilityIdentifier("signet-connect-skeleton")
    }
}

/// Skeleton matching ThreadHomeScreen's inbox rows (orb + title/subtitle + timestamp).
struct ThreadListSkeleton: View {
    var rows: Int = 5
    private let titleFractions: [CGFloat] = [0.62, 0.48, 0.72, 0.54, 0.66]
    private let subtitleFractions: [CGFloat] = [0.84, 0.70, 0.78, 0.62, 0.80]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<rows, id: \.self) { index in
                HStack(spacing: 14) {
                    SkeletonCircle(diameter: 38, elevated: true)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            GeometryReader { proxy in
                                SkeletonLine(
                                    width: proxy.size.width * titleFractions[index % titleFractions.count],
                                    height: 12,
                                    elevated: true
                                )
                            }
                            .frame(height: 12)
                            SkeletonLine(width: 34, height: 9, elevated: false)
                        }
                        GeometryReader { proxy in
                            SkeletonLine(
                                width: proxy.size.width * subtitleFractions[index % subtitleFractions.count],
                                height: 10,
                                elevated: false
                            )
                        }
                        .frame(height: 10)
                    }
                }
                .padding(.vertical, 14)
                .padding(.horizontal, ChatTheme.gutter)
            }
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading threads")
        .accessibilityIdentifier("thread-list-skeleton")
    }
}

/// Skeleton matching ChatPicker's grouped chat card or plain project row list.
struct ChatListSkeleton: View {
    var rows: Int = 5
    var grouped: Bool = true
    var label: String = "Loading chats"
    private let titleFractions: [CGFloat] = [0.64, 0.46, 0.74, 0.56, 0.68]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let content = VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { index in
                if index > 0 {
                    Divider()
                        .overlay(ChatTheme.sidebarDivider)
                        .padding(.leading, grouped ? 44 : 0)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 12) {
                    SkeletonCircle(diameter: 20, elevated: false)
                    VStack(alignment: .leading, spacing: 7) {
                        GeometryReader { proxy in
                            SkeletonLine(
                                width: proxy.size.width * titleFractions[index % titleFractions.count],
                                height: 12,
                                elevated: true
                            )
                        }
                        .frame(height: 12)
                        SkeletonLine(width: 96, height: 9, elevated: false)
                    }
                    Spacer(minLength: 8)
                    SkeletonLine(width: 30, height: 9, elevated: false)
                }
                .padding(.vertical, 13)
                .padding(.horizontal, grouped ? 12 : 0)
            }
        }

        Group {
            if grouped {
                content
                    .background(ChatTheme.surface, in: shape)
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
            } else {
                content
            }
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier("chat-list-skeleton")
    }
}

/// Skeleton matching WorkspaceJobsView (agent header + scheduled job rows) and AgentJobsSheet.
struct JobsListSkeleton: View {
    var showAgentHeader: Bool = true
    var rows: Int = 3
    private let nameWidths: [CGFloat] = [152, 184, 132, 168]
    private let scheduleWidths: [CGFloat] = [116, 144, 102, 128]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showAgentHeader {
                HStack(spacing: 10) {
                    SkeletonCircle(diameter: 30, elevated: true)
                    SkeletonLine(width: 104, height: 13, elevated: true)
                    Spacer()
                    SkeletonCircle(diameter: 30, elevated: false)
                }
                .padding(.bottom, 12)
            }

            ForEach(0..<rows, id: \.self) { index in
                if index > 0 {
                    Divider()
                        .overlay(ChatTheme.sidebarDivider)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 7) {
                        SkeletonLine(width: nameWidths[index % nameWidths.count], height: 13, elevated: true)
                        SkeletonLine(width: scheduleWidths[index % scheduleWidths.count], height: 10, elevated: false)
                    }
                    Spacer(minLength: 8)
                    SkeletonLine(width: 48, height: 10, elevated: false)
                }
                .padding(.vertical, 14)
            }
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading scheduled jobs")
        .accessibilityIdentifier("jobs-list-skeleton")
    }
}

/// Skeleton matching SubscriptionUsageSheet's UsageWindowCard stack.
struct UsageWindowsSkeleton: View {
    var cards: Int = 2

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<cards, id: \.self) { index in
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        SkeletonLine(width: index == 0 ? 118 : 146, height: 12, elevated: true)
                        Spacer()
                        SkeletonLine(width: 44, height: 12, elevated: true)
                    }
                    SkeletonBlock(cornerRadius: 4, elevated: false, showBorder: false, shimmer: true)
                        .frame(maxWidth: .infinity)
                        .frame(height: 6)
                    SkeletonLine(width: index == 0 ? 132 : 108, height: 9, elevated: false)
                }
                .padding(14)
                .background(ChatTheme.surface, in: shape)
                .overlay {
                    shape.strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Checking subscription usage")
    }
}

/// Skeleton matching SignetAccountsScreen's inset-grouped service catalog rows.
struct SignetServiceRowSkeleton: View {
    var titleWidth: CGFloat = 112
    var subtitleWidth: CGFloat = 164

    var body: some View {
        HStack(spacing: 12) {
            SkeletonBlock(cornerRadius: 9, elevated: true, showBorder: false, shimmer: false)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 6) {
                SkeletonLine(width: titleWidth, height: 12, elevated: true)
                SkeletonLine(width: subtitleWidth, height: 10, elevated: false)
            }
            Spacer(minLength: 8)
            SkeletonBlock(cornerRadius: 13, elevated: true, showBorder: false, shimmer: false)
                .frame(width: 66, height: 26)
        }
        .padding(.vertical, 4)
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Skeleton matching VoiceSelectorSheet's orb stage and bottom voice strip.
struct VoiceSelectorSkeleton: View {
    var label: String = "Loading voices"

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            SkeletonBlock(cornerRadius: 72, elevated: true, showBorder: true, shimmer: true)
                .frame(width: 144, height: 144)

            VStack(spacing: 10) {
                SkeletonLine(width: 132, height: 16, elevated: true)
                SkeletonLine(width: 210, height: 11, elevated: false)
            }
            .skeletonPulse()

            Spacer()

            HStack(spacing: 10) {
                ForEach(0..<4, id: \.self) { index in
                    SkeletonBlock(cornerRadius: 16, elevated: index == 0, showBorder: true, shimmer: false)
                        .frame(width: 78, height: 36)
                }
            }
            .skeletonPulse()
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

/// Skeleton matching CodeReviewSourceView's file path header and indented source lines.
struct CodeSourceSkeleton: View {
    private let lines: [(indent: CGFloat, width: CGFloat)] = [
        (0, 0.56), (0, 0.42), (0, 0.0),
        (0, 0.68), (18, 0.74), (18, 0.52), (36, 0.64), (36, 0.48),
        (18, 0.34), (0, 0.14), (0, 0.0),
        (0, 0.60), (18, 0.80), (18, 0.58), (36, 0.44), (0, 0.16),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SkeletonLine(width: 190, height: 11, elevated: true)

                GeometryReader { proxy in
                    let usable = max(proxy.size.width - 24, 160)
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            if line.width > 0 {
                                SkeletonLine(
                                    width: max(28, (usable - line.indent) * line.width),
                                    height: 10,
                                    elevated: line.indent == 0
                                )
                                .padding(.leading, line.indent)
                            } else {
                                Color.clear.frame(height: 6)
                            }
                        }
                    }
                }
                .frame(height: 310)
                .padding(14)
                .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            .padding()
        }
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Opening source")
        .accessibilityIdentifier("code-source-skeleton")
    }
}

/// Reusable list/form row skeleton for projects, folders, branches, tools, search, and rate limits.
struct SkeletonListRow: View {
    var showLeadingIcon: Bool = true
    var showSubtitle: Bool = false
    var showTrailingValue: Bool = false
    var titleWidth: CGFloat = 148
    var subtitleWidth: CGFloat = 196
    var trailingWidth: CGFloat = 46

    var body: some View {
        HStack(spacing: 12) {
            if showLeadingIcon {
                SkeletonBlock(cornerRadius: 6, elevated: true, showBorder: false, shimmer: false)
                    .frame(width: 22, height: 22)
            }
            VStack(alignment: .leading, spacing: 6) {
                SkeletonLine(width: titleWidth, height: 12, elevated: true)
                if showSubtitle {
                    SkeletonLine(width: subtitleWidth, height: 9, elevated: false)
                }
            }
            if showTrailingValue {
                Spacer(minLength: 8)
                SkeletonLine(width: trailingWidth, height: 11, elevated: false)
            }
        }
        .padding(.vertical, 4)
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Skeleton for TerminalScreen while establishing an SSH/PTY session.
struct TerminalSkeleton: View {
    let deviceName: String
    private let widths: [CGFloat] = [148, 224, 186, 112, 240, 164]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(widths.enumerated()), id: \.offset) { index, width in
                HStack(spacing: 8) {
                    if index == 0 || index == 4 {
                        SkeletonLine(width: 14, height: 10, style: .dark, elevated: true)
                    }
                    SkeletonLine(width: width, height: 10, style: .dark, elevated: index % 2 == 0)
                }
            }
            Spacer()
            HStack(spacing: 8) {
                SkeletonCircle(diameter: 7, style: .dark, elevated: true)
                Text("Connecting to \(deviceName)…")
                    .font(.footnote.monospaced())
                    .foregroundStyle(ChatTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(20)
        .skeletonPulse()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminal-connecting-skeleton")
    }
}

/// Skeleton for RemoteBrowserScreen while WebRTC video frames are connecting.
struct RemoteBrowserSkeleton: View {
    let statusMessage: String

    var body: some View {
        ZStack {
            ChatTheme.background
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    SkeletonBlock(cornerRadius: 8, elevated: true, showBorder: false, shimmer: false)
                        .frame(width: 28, height: 28)
                    SkeletonLine(width: 132, height: 12, elevated: true)
                    Spacer()
                    SkeletonLine(width: 56, height: 10, elevated: false)
                }

                SkeletonImage(cornerRadius: 16, symbol: "globe", symbolSize: 26)
                    .frame(maxWidth: .infinity)
                    .frame(height: 196)

                VStack(alignment: .leading, spacing: 10) {
                    SkeletonLine(width: 220, height: 14, elevated: true)
                    SkeletonLine(height: 10, elevated: false)
                    SkeletonLine(width: 260, height: 10, elevated: false)
                }

                HStack(spacing: 12) {
                    SkeletonBlock(cornerRadius: 14, elevated: true, showBorder: true, shimmer: true)
                        .frame(maxWidth: .infinity)
                        .frame(height: 108)
                    SkeletonBlock(cornerRadius: 14, elevated: true, showBorder: true, shimmer: true)
                        .frame(maxWidth: .infinity)
                        .frame(height: 108)
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .skeletonPulse()

            Text(statusMessage)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.ink)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .chatGlass(in: Capsule())
                .accessibilityIdentifier("remote-browser-status")
        }
        .allowsHitTesting(false)
    }
}

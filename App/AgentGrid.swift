import RiptideCore
import SwiftUI
import UIKit

/// Horizontal living agent presence strip mounted at the top of the Unified Home screen.
/// Shows each agent as a ringless feathered portrait or pure luminous mist cloud with soft
/// diffused backlight glow. Single-tap opens Main Chat; long-press exposes Terminal, photo
/// editing, new thread, and host controls.
struct AgentGrid: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var editingPhoto: WorkspaceAgent?
    @State private var pairing = false
    @State private var forgetting: RemoteProfile?
    @State private var forgetIssue: String?

    var body: some View {
        let items = workspace.threadItems
        let urgent = Set(items.compactMap { item -> String? in
            let needsApproval = item.status == .approval || item.status == .input
                || item.attentionReason == .approval || item.attentionReason == .input
            return needsApproval ? item.id.workspace : nil
        }).union(workspace.approvalIDs.map(\.chat.workspace))
        let replyWaiting = Set(items.compactMap { item -> String? in
            let hasReply = item.hasUnread || item.attentionReason == .reply || item.attentionReason == .followUp
            return (hasReply && !item.isSettled) ? item.id.workspace : nil
        })
        let working = activeWorkingWorkspaces()
        let agents = orderedAgents(from: workspace.rosterAgents(), urgent: urgent, replyWaiting: replyWaiting, working: working)

        VStack(alignment: .leading, spacing: 0) {
            if let forgetIssue {
                Text(forgetIssue)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .padding(.horizontal, ChatTheme.gutter)
                    .padding(.bottom, 6)
            }

            if agents.isEmpty {
                emptyPairBanner
                    .padding(.horizontal, ChatTheme.gutter)
                    .padding(.vertical, 12)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 18) {
                        ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                            stripAgentNode(
                                agent: agent,
                                index: index,
                                needsAttention: urgent.contains(agent.id),
                                hasReplyWaiting: replyWaiting.contains(agent.id),
                                isWorking: working.contains(agent.id)
                            )
                        }
                        pairHostNode
                    }
                    .padding(.horizontal, ChatTheme.gutter)
                    .padding(.top, 14)
                    .padding(.bottom, 14)
                }
                .scrollClipDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("agent-grid")
            }

            Rectangle()
                .fill(ChatTheme.border.opacity(0.65))
                .frame(height: 0.5)
        }
        .sheet(item: $editingPhoto) { agent in
            AgentAvatarEditor(agent: agent).environment(workspace)
        }
        .sheet(isPresented: $pairing, onDismiss: {
            workspace.warmAllWorkspaces()
        }) {
            PairRemoteScreen(store: workspace.remotes)
        }
        .confirmationDialog(
            "Forget this remote?",
            isPresented: Binding(
                get: { forgetting != nil },
                set: { if !$0 { forgetting = nil } }
            ),
            titleVisibility: .visible,
            presenting: forgetting
        ) { profile in
            Button("Forget", role: .destructive) {
                do {
                    try workspace.remotes.forget(profile)
                    workspace.forgot(profile.id.uuidString)
                    forgetIssue = nil
                } catch {
                    forgetIssue = error.localizedDescription
                }
                forgetting = nil
            }
        } message: { _ in
            Text("Riptide removes the connection and its token from this device. Chats on the host stay in place.")
        }
    }

    // MARK: - Strip Agent Node

    private func stripAgentNode(
        agent: WorkspaceAgent,
        index: Int,
        needsAttention: Bool,
        hasReplyWaiting: Bool,
        isWorking: Bool
    ) -> some View {
        let isDemo = agent.connector == "Demo"
        let profile = workspace.profile(agent.id)
        let isPinned = workspace.favorites.contains(agent.id)
        let status = workspace.connectionStatus(for: agent.id)
        let isCodexConnector = agent.id == WorkspaceRoute.codexConnector.workspace
        let isOffline: Bool = {
            if isDemo { return false }
            if case .offline = status { return true }
            return false
        }()
        let statusText = shortStatusLabel(
            isDemo: isDemo,
            status: status,
            needsAttention: needsAttention,
            hasReplyWaiting: hasReplyWaiting,
            isWorking: isWorking
        )
        let statusColor = shortStatusColor(
            isDemo: isDemo,
            status: status,
            needsAttention: needsAttention,
            hasReplyWaiting: hasReplyWaiting,
            isWorking: isWorking
        )
        let summary = accessibilitySummary(
            isDemo: isDemo,
            status: status,
            needsAttention: needsAttention,
            hasReplyWaiting: hasReplyWaiting,
            isWorking: isWorking
        )

        return Button {
            workspace.openMainChat(agent.id)
        } label: {
            VStack(spacing: 6) {
                AgentEtherealOrb(
                    agent: agent,
                    diameter: 50,
                    isWorking: isWorking,
                    needsAttention: needsAttention,
                    hasReplyWaiting: hasReplyWaiting,
                    isOffline: isOffline,
                    isFocused: false,
                    phase: Double(index) * 1.45
                )

                VStack(spacing: 2) {
                    Text(agent.name)
                        .font(.caption.weight(.medium))
                        .tracking(-0.2)
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)

                    Text(statusText.uppercased())
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                }
                .frame(width: 68)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(agent.name)
        .accessibilityValue(summary)
        .accessibilityHint("Opens Main Chat. Hold for Terminal and agent options.")
        .accessibilityIdentifier("sidebar-agent-\(agent.id)")
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contextMenu {
            agentContextMenu(
                agent: agent,
                profile: profile,
                isPinned: isPinned,
                isCodexConnector: isCodexConnector
            )
        }
    }

    @ViewBuilder
    private func agentContextMenu(
        agent: WorkspaceAgent,
        profile: RemoteProfile?,
        isPinned: Bool,
        isCodexConnector: Bool
    ) -> some View {
        Button("Open Main Chat", systemImage: "bubble.left") {
            workspace.openMainChat(agent.id)
        }

        if workspace.canOpenTerminal(for: agent.id) {
            Button("Open Terminal", systemImage: "terminal") {
                workspace.openTerminal(for: agent.id)
            }
            .accessibilityIdentifier("agent-context-open-terminal-\(agent.id)")
        }

        if !isCodexConnector {
            Button("New thread", systemImage: "square.and.pencil") {
                workspace.presentNewThread(workspaceID: agent.id)
            }
        }

        Button("Edit profile photo", systemImage: "person.crop.circle") {
            editingPhoto = agent
        }
        .accessibilityIdentifier("edit-agent-photo")

        Divider()

        Button(isPinned ? "Unpin agent" : "Pin agent", systemImage: isPinned ? "pin.slash" : "pin") {
            workspace.toggleFavorite(agent.id)
        }

        if let profile {
            Button("Reconnect host", systemImage: "arrow.clockwise") {
                workspace.reconnectWorkspace(agent.id)
            }

            Button("Copy workspace ID", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = profile.id.uuidString
            }

            Divider()

            Button("Forget remote", systemImage: "trash", role: .destructive) {
                forgetting = profile
            }
        }
    }

    private var pairHostNode: some View {
        Button {
            pairing = true
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.032))
                        .frame(width: 50, height: 50)
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(0.16),
                            style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
                        )
                        .frame(width: 50, height: 50)
                    RiptideIcon(glyph: .plus, size: 17, weight: 1.5)
                        .foregroundStyle(ChatTheme.ink.opacity(0.55))
                }
                .frame(width: 56, height: 56)

                VStack(spacing: 2) {
                    Text("Pair")
                        .font(.caption.weight(.medium))
                        .tracking(-0.2)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)

                    Text("HOST")
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(ChatTheme.muted.opacity(0.6))
                        .lineLimit(1)
                }
                .frame(width: 60)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pair remote host")
        .accessibilityIdentifier("agent-grid-pair-remote")
    }

    private var emptyPairBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("No agents paired")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                Text("Pair a Hermes, OpenClaw, or ACP host.")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }
            Spacer(minLength: 8)
            Button {
                pairing = true
            } label: {
                HStack(spacing: 5) {
                    RiptideIcon(glyph: .plus, size: 13, weight: 1.8)
                    Text("Pair")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(ChatTheme.background)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-grid-pair-remote")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Helpers

    private func activeWorkingWorkspaces() -> Set<String> {
        var working = Set<String>()
        for model in workspace.roster where !model.workingChats.isEmpty {
            working.insert(model.target.id)
        }
        for profile in workspace.remotes.profiles {
            let id = profile.id.uuidString
            if let model = workspace.preparedRemoteModel(for: id), !model.workingChats.isEmpty {
                working.insert(id)
            }
        }
        return working
    }

    private func orderedAgents(
        from agents: [WorkspaceAgent],
        urgent: Set<String>,
        replyWaiting: Set<String>,
        working: Set<String>
    ) -> [WorkspaceAgent] {
        agents.enumerated().sorted { lhs, rhs in
            let lScore = priorityScore(lhs.element, urgent: urgent, replyWaiting: replyWaiting, working: working)
            let rScore = priorityScore(rhs.element, urgent: urgent, replyWaiting: replyWaiting, working: working)
            if lScore != rScore { return lScore < rScore }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func priorityScore(
        _ agent: WorkspaceAgent,
        urgent: Set<String>,
        replyWaiting: Set<String>,
        working: Set<String>
    ) -> Int {
        if urgent.contains(agent.id) { return 0 }
        if replyWaiting.contains(agent.id) { return 1 }
        if working.contains(agent.id) { return 2 }
        if workspace.favorites.contains(agent.id) { return 3 }
        return 4
    }

    private func shortStatusLabel(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        hasReplyWaiting: Bool,
        isWorking: Bool
    ) -> String {
        if needsAttention { return "Approval" }
        if hasReplyWaiting { return "Reply" }
        if isWorking { return "Working" }
        if isDemo { return "Ready" }
        switch status {
        case .connected: return "Ready"
        case .connecting: return "Linking"
        case .reconnecting: return "Retry"
        case .offline: return "Offline"
        }
    }

    private func shortStatusColor(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        hasReplyWaiting: Bool,
        isWorking: Bool
    ) -> Color {
        if needsAttention { return ChatTheme.attention }
        if hasReplyWaiting { return ChatTheme.sidebarAccent }
        if isWorking { return ChatTheme.sidebarAccent.opacity(0.82) }
        if isDemo { return ChatTheme.muted.opacity(0.68) }
        switch status {
        case .connected: return ChatTheme.muted.opacity(0.68)
        case .connecting, .reconnecting: return ChatTheme.attention
        case .offline: return ChatTheme.warning
        }
    }

    private func accessibilitySummary(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        hasReplyWaiting: Bool,
        isWorking: Bool
    ) -> String {
        var parts: [String] = [isDemo ? "Demo" : status.statusLabel]
        if needsAttention { parts.append("Needs attention") }
        else if hasReplyWaiting { parts.append("Reply waiting") }
        else if isWorking { parts.append("Working") }
        return parts.joined(separator: ", ")
    }
}

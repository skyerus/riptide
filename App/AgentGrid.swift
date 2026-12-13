import RiptideCore
import SwiftUI
import UIKit

/// The roster keeps urgent work first and the existing per-agent context menus.
struct AgentGrid: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var editingPhoto: WorkspaceAgent?
    @State private var jobsAgent: WorkspaceAgent?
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
        let working = activeWorkingWorkspaces().union(items.compactMap { $0.isWorking ? $0.id.workspace : nil })
        let agents = orderedAgents(from: workspace.rosterAgents(), urgent: urgent, replyWaiting: replyWaiting, working: working)

        VStack(alignment: .leading, spacing: 0) {
            if let forgetIssue {
                Text(forgetIssue)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .padding(.horizontal, 27)
                    .padding(.bottom, 6)
            }

            if agents.isEmpty {
                emptyPairBanner
                    .padding(.horizontal, 27)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(agents) { agent in
                            agentRow(
                                agent: agent,
                                needsAttention: urgent.contains(agent.id),
                                hasReplyWaiting: replyWaiting.contains(agent.id),
                                isWorking: working.contains(agent.id)
                            )
                        }
                    }
                    .padding(.horizontal, 27)
                    .padding(.bottom, 18)
                }
                .accessibilityIdentifier("agent-grid")
            }
        }
        .sheet(item: $editingPhoto) { agent in
            AgentAvatarEditor(agent: agent).environment(workspace)
        }
        .sheet(item: $jobsAgent) { agent in
            if let model = workspace.agentChatModel(for: agent.id) {
                AgentJobsSheet(
                    agentName: agent.name,
                    model: model,
                    onEditInChat: { draft in
                        jobsAgent = nil
                        workspace.openMainChatWithDraft(agent.id, draft: draft)
                    }
                )
            }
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

    // MARK: - Agent row

    private func agentRow(
        agent: WorkspaceAgent,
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
        let isHighlighted = needsAttention || hasReplyWaiting || isWorking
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
            HStack(spacing: 16) {
                AgentEtherealOrb(agent: agent, diameter: 38, isWorking: isWorking,
                                 needsAttention: needsAttention, hasReplyWaiting: hasReplyWaiting,
                                 isOffline: isOffline)
                VStack(alignment: .leading, spacing: 4) {
                    Text(agent.name).font(.body.weight(.medium)).foregroundStyle(ChatTheme.ink)
                    Text(isHighlighted ? summary : (isDemo ? "Demo" : status.statusLabel))
                        .font(.subheadline).foregroundStyle(needsAttention ? ChatTheme.attention : ChatTheme.muted)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                if isWorking { MoonpoolBars() }
                if isPinned { Image(systemName: "pin.fill").font(.caption) }
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(ChatTheme.muted)
            }
            .frame(minHeight: 77)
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

        if workspace.agentChatModel(for: agent.id) != nil {
            Button("Scheduled jobs", systemImage: "clock") {
                jobsAgent = agent
            }
            .accessibilityIdentifier("agent-context-jobs-\(agent.id)")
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

    private var emptyPairBanner: some View {
        HStack(spacing: 14) {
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
                Text("Pair")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.background)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-grid-pair-remote")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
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

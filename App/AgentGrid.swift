import RiptideCore
import SwiftUI
import UIKit

struct AgentGrid: View {
    @Environment(WorkspaceState.self) private var workspace
    @ScaledMetric(relativeTo: .title3) private var avatarSize = 46.0
    @State private var editingPhoto: WorkspaceAgent?
    @State private var pairing = false
    @State private var forgetting: RemoteProfile?
    @State private var forgetIssue: String?

    var body: some View {
        let agents = workspace.rosterAgents()
        let urgent = Set(workspace.approvalIDs.map(\.chat.workspace))
        let workingWorkspaces = activeWorkingWorkspaces()

        let pinnedAgents = agents.filter { workspace.favorites.contains($0.id) && $0.connector != "Demo" }
        let pairedAgents = agents.filter { !workspace.favorites.contains($0.id) && $0.connector != "Demo" }
        let demoAgents = agents.filter { $0.connector == "Demo" }
        let sectionCount = [pinnedAgents.isEmpty, pairedAgents.isEmpty, demoAgents.isEmpty].count { !$0 }

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let forgetIssue {
                    Text(forgetIssue)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.warning)
                        .padding(.horizontal, 4)
                }

                if agents.isEmpty {
                    emptyState
                } else {
                    if !pinnedAgents.isEmpty {
                        agentSection(
                            title: sectionCount > 1 ? "Pinned" : nil,
                            agents: pinnedAgents,
                            urgent: urgent,
                            working: workingWorkspaces
                        )
                    }
                    if !pairedAgents.isEmpty {
                        agentSection(
                            title: sectionCount > 1 ? (pinnedAgents.isEmpty ? "Paired" : "Other agents") : nil,
                            agents: pairedAgents,
                            urgent: urgent,
                            working: workingWorkspaces
                        )
                    }
                    if !demoAgents.isEmpty {
                        agentSection(
                            title: sectionCount > 1 ? "Demo" : nil,
                            agents: demoAgents,
                            urgent: urgent,
                            working: workingWorkspaces
                        )
                    }
                }
            }
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .accessibilityIdentifier("agent-grid")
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

    @ViewBuilder
    private func agentSection(
        title: String?,
        agents: [WorkspaceAgent],
        urgent: Set<String>,
        working: Set<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                        .accessibilityAddTraits(.isHeader)
                    Rectangle()
                        .fill(ChatTheme.sidebarDivider)
                        .frame(height: 0.5)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 2)
            }
            LazyVStack(spacing: 10) {
                ForEach(agents) { agent in
                    agentCard(
                        agent,
                        needsAttention: urgent.contains(agent.id),
                        isWorking: working.contains(agent.id)
                    )
                }
            }
        }
    }

    private func agentCard(
        _ agent: WorkspaceAgent,
        needsAttention: Bool,
        isWorking: Bool
    ) -> some View {
        let isDemo = agent.connector == "Demo"
        let profile = workspace.profile(agent.id)
        let isPinned = workspace.favorites.contains(agent.id)
        let status = workspace.connectionStatus(for: agent.id)
        let isCodexConnector = agent.id == WorkspaceRoute.codexConnector.workspace
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        return HStack(spacing: 10) {
            Button {
                workspace.openMainChat(agent.id)
            } label: {
                HStack(spacing: 12) {
                    AgentAvatar(agent: agent, size: min(avatarSize, 58))
                        .overlay(alignment: .bottomTrailing) {
                            if needsAttention {
                                Circle()
                                    .fill(ChatTheme.attention)
                                    .frame(width: 11, height: 11)
                                    .padding(2)
                                    .background(ChatTheme.surface, in: Circle())
                                    .offset(x: 1, y: 1)
                                    .accessibilityHidden(true)
                            }
                        }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(agent.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(ChatTheme.ink)
                                .lineLimit(1)

                            if isPinned {
                                RiptideIcon(glyph: .pin, size: 12, weight: 1.55)
                                    .foregroundStyle(ChatTheme.muted)
                            }

                            if !isDemo {
                                connectorBadge(agent.connector)
                            }
                        }

                        statusLine(
                            isDemo: isDemo,
                            status: status,
                            needsAttention: needsAttention,
                            isWorking: isWorking
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 12)
                .padding(.leading, 14)
                .padding(.trailing, isCodexConnector ? 14 : 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(agent.name)
            .accessibilityValue(accessibilitySummary(isDemo: isDemo, status: status, needsAttention: needsAttention, isWorking: isWorking))
            .accessibilityHint("Opens Main Chat")
            .accessibilityIdentifier("sidebar-agent-\(agent.id)")
            .contextMenu {
                Button("Edit profile photo", systemImage: "person.crop.circle") {
                    editingPhoto = agent
                }
                .accessibilityIdentifier("edit-agent-photo")

                if !isCodexConnector {
                    Button("New side chat", systemImage: "square.and.pencil") {
                        workspace.presentNewThread(workspaceID: agent.id)
                    }
                }

                if workspace.canOpenTerminal(for: agent.id) {
                    Button("Open terminal", systemImage: "terminal") {
                        workspace.openTerminal(for: agent.id)
                    }
                    .accessibilityIdentifier("agent-context-open-terminal-\(agent.id)")
                }

                if let profile {
                    Button(isPinned ? "Unpin agent" : "Pin agent", systemImage: isPinned ? "pin.slash" : "pin") {
                        workspace.toggleFavorite(agent.id)
                    }
                    Button("Reconnect", systemImage: "arrow.clockwise") {
                        workspace.reconnectWorkspace(agent.id)
                    }
                    Button("Copy workspace ID", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = agent.id
                    }
                    Divider()
                    Button("Forget remote", systemImage: "trash", role: .destructive) {
                        forgetting = profile
                    }
                }
            }

            if !isCodexConnector {
                HStack(spacing: 4) {
                    if workspace.canOpenTerminal(for: agent.id) {
                        Button {
                            workspace.openTerminal(for: agent.id)
                        } label: {
                            RiptideIcon(glyph: .terminal, size: 16, weight: 1.55)
                                .foregroundStyle(ChatTheme.ink.opacity(0.84))
                                .frame(width: 34, height: 34)
                                .background(ChatTheme.background.opacity(0.55), in: Circle())
                                .overlay {
                                    Circle()
                                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                }
                                .frame(width: 40, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open terminal on \(agent.name)")
                        .accessibilityIdentifier("agent-open-terminal-\(agent.id)")
                    }

                    Button {
                        workspace.presentNewThread(workspaceID: agent.id)
                    } label: {
                        RiptideIcon(glyph: .plus, size: 16, weight: 1.6)
                            .foregroundStyle(ChatTheme.ink.opacity(0.84))
                            .frame(width: 34, height: 34)
                            .background(ChatTheme.background.opacity(0.55), in: Circle())
                            .overlay {
                                Circle()
                                    .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                    .allowsHitTesting(false)
                            }
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New thread in \(agent.name)")
                    .accessibilityIdentifier("agent-new-thread-\(agent.id)")
                }
                .padding(.trailing, 8)
            }
        }
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(needsAttention ? ChatTheme.attention.opacity(0.4) : ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func connectorBadge(_ connector: String) -> some View {
        Text(connector)
            .font(.caption2.weight(.medium))
            .foregroundStyle(ChatTheme.muted)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(ChatTheme.raised, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .fixedSize(horizontal: true, vertical: false)
    }

    private func statusLine(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        isWorking: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if isDemo {
                Circle()
                    .fill(ChatTheme.muted.opacity(0.65))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("Demo")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            } else {
                ConnectionStatusDot(status: status, size: 7)
                Text(status.statusLabel)
                    .font(.caption)
                    .foregroundStyle(statusTextColor(for: status))
                    .lineLimit(1)
            }

            if needsAttention {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityHidden(true)
                Text("Needs attention")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.attention)
                    .lineLimit(1)
            } else if isWorking {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityHidden(true)
                Text("Working")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .lineLimit(1)
            }
        }
    }

    private func statusTextColor(for status: HeaderConnectionStatus) -> Color {
        switch status {
        case .connected:
            ChatTheme.muted
        case .connecting, .reconnecting:
            ChatTheme.attention
        case .offline:
            ChatTheme.warning
        }
    }

    private func accessibilitySummary(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        isWorking: Bool
    ) -> String {
        var parts: [String] = [isDemo ? "Demo" : status.statusLabel]
        if needsAttention { parts.append("Needs attention") }
        else if isWorking { parts.append("Working") }
        return parts.joined(separator: ", ")
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            RiptideBrandMark(size: 28, color: ChatTheme.sidebarAccent)
            Text("No agents paired")
                .font(.headline.weight(.medium))
                .foregroundStyle(ChatTheme.ink)
            Text("Pair a Hermes, OpenClaw, or ACP-compatible host to start chatting.")
                .font(.subheadline)
                .foregroundStyle(ChatTheme.muted)
                .multilineTextAlignment(.center)
            Button {
                pairing = true
            } label: {
                HStack(spacing: 7) {
                    RiptideIcon(glyph: .plus, size: 14, weight: 1.8)
                    Text("Pair remote")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(ChatTheme.background)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-grid-pair-remote")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 20)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }
}

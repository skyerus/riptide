import RiptideCore
import SwiftUI
import UIKit

struct AgentGrid: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focusedAgentID: String?
    @State private var editingPhoto: WorkspaceAgent?
    @State private var pairing = false
    @State private var forgetting: RemoteProfile?
    @State private var forgetIssue: String?

    var body: some View {
        let agents = orderedAgents(
            from: workspace.rosterAgents(),
            urgent: Set(workspace.approvalIDs.map(\.chat.workspace)),
            working: activeWorkingWorkspaces()
        )
        let urgent = Set(workspace.approvalIDs.map(\.chat.workspace))
        let workingWorkspaces = activeWorkingWorkspaces()
        let focused = resolveFocusedAgent(from: agents, urgent: urgent, working: workingWorkspaces)

        ZStack {
            ChatTheme.background.ignoresSafeArea()

            if !agents.isEmpty {
                orbitalBackdrop
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            ScrollView {
                VStack(spacing: 14) {
                    if let forgetIssue {
                        Text(forgetIssue)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.warning)
                            .padding(.horizontal, ChatTheme.gutter)
                    }

                    if agents.isEmpty {
                        emptyState
                            .padding(.horizontal, ChatTheme.gutter)
                            .padding(.top, 24)
                    } else {
                        orbitalField(
                            agents: agents,
                            urgent: urgent,
                            working: workingWorkspaces,
                            focusedID: focused?.id
                        )
                    }
                }
                .padding(.top, agents.count <= 2 ? 92 : (agents.count <= 4 ? 52 : 36))
                .padding(.bottom, focused == nil ? 28 : 112)
            }
            .accessibilityIdentifier("agent-grid")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let focused {
                focusedAgentDock(
                    agent: focused,
                    allAgents: agents,
                    needsAttention: urgent.contains(focused.id),
                    isWorking: workingWorkspaces.contains(focused.id)
                )
            }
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

    // MARK: - Orbital Backdrop

    private var orbitalBackdrop: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let center = CGPoint(x: w * 0.5, y: h * 0.42)

            Canvas { context, _ in
                for radius in [w * 0.28, w * 0.48, w * 0.68] {
                    let rect = CGRect(
                        x: center.x - radius,
                        y: center.y - radius,
                        width: radius * 2,
                        height: radius * 2
                    )
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(Color.white.opacity(0.032)),
                        lineWidth: 0.75
                    )
                }
            }
        }
    }

    // MARK: - Staggered Orbital Field

    private func orbitalField(
        agents: [WorkspaceAgent],
        urgent: Set<String>,
        working: Set<String>,
        focusedID: String?
    ) -> some View {
        let rows = chunkedPairs(agents)

        return LazyVStack(spacing: agents.count <= 4 ? 10 : 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, pair in
                if pair.count == 1, let single = pair.first {
                    let globalIdx = rowIndex * 2
                    orbitalNode(
                        single,
                        index: globalIdx,
                        totalCount: agents.count,
                        needsAttention: urgent.contains(single.id),
                        isWorking: working.contains(single.id),
                        isFocused: single.id == focusedID
                    )
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, agents.count == 1 ? 56 : 10)
                } else if pair.count == 2 {
                    let leftAgent = pair[0]
                    let rightAgent = pair[1]
                    let leftIdx = rowIndex * 2
                    let rightIdx = leftIdx + 1
                    let reverseStagger = rowIndex % 2 == 1

                    HStack(alignment: .top, spacing: 12) {
                        orbitalNode(
                            leftAgent,
                            index: leftIdx,
                            totalCount: agents.count,
                            needsAttention: urgent.contains(leftAgent.id),
                            isWorking: working.contains(leftAgent.id),
                            isFocused: leftAgent.id == focusedID
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.top, reverseStagger ? 32 : 4)

                        orbitalNode(
                            rightAgent,
                            index: rightIdx,
                            totalCount: agents.count,
                            needsAttention: urgent.contains(rightAgent.id),
                            isWorking: working.contains(rightAgent.id),
                            isFocused: rightAgent.id == focusedID
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.top, reverseStagger ? 4 : 42)
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
    }

    private func orbitalNode(
        _ agent: WorkspaceAgent,
        index: Int,
        totalCount: Int,
        needsAttention: Bool,
        isWorking: Bool,
        isFocused: Bool
    ) -> some View {
        let isDemo = agent.connector == "Demo"
        let profile = workspace.profile(agent.id)
        let isPinned = workspace.favorites.contains(agent.id)
        let status = workspace.connectionStatus(for: agent.id)
        let isCodexConnector = agent.id == WorkspaceRoute.codexConnector.workspace
        let diameter = orbDiameter(
            index: index,
            totalCount: totalCount,
            needsAttention: needsAttention,
            isWorking: isWorking,
            isPinned: isPinned
        )
        let phase = Double(index) * 1.65

        return orbitalNodeButton(
            agent: agent,
            diameter: diameter,
            phase: phase,
            isDemo: isDemo,
            profile: profile,
            isPinned: isPinned,
            status: status,
            isCodexConnector: isCodexConnector,
            needsAttention: needsAttention,
            isWorking: isWorking,
            isFocused: isFocused
        )
    }

    private func orbitalNodeButton(
        agent: WorkspaceAgent,
        diameter: CGFloat,
        phase: Double,
        isDemo: Bool,
        profile: RemoteProfile?,
        isPinned: Bool,
        status: HeaderConnectionStatus,
        isCodexConnector: Bool,
        needsAttention: Bool,
        isWorking: Bool,
        isFocused: Bool
    ) -> some View {
        let statusText = shortOrbStatus(isDemo: isDemo, status: status, needsAttention: needsAttention, isWorking: isWorking)
        let statusColor = orbStatusColor(isDemo: isDemo, status: status, needsAttention: needsAttention, isWorking: isWorking)
        let summary = accessibilitySummary(isDemo: isDemo, status: status, needsAttention: needsAttention, isWorking: isWorking)
        let isOffline: Bool = {
            if isDemo { return false }
            if case .offline = status { return true }
            return false
        }()

        return Button {
            focusedAgentID = agent.id
            workspace.openMainChat(agent.id)
        } label: {
            VStack(spacing: 8) {
                AgentEtherealOrb(
                    agent: agent,
                    diameter: diameter,
                    isWorking: isWorking,
                    needsAttention: needsAttention,
                    isOffline: isOffline,
                    isFocused: isFocused,
                    phase: phase
                )

                VStack(spacing: 2) {
                    HStack(spacing: 4) {
                        Text(agent.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(1)

                        if isPinned {
                            RiptideIcon(glyph: .pin, size: 10, weight: 1.6)
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }

                    Text(statusText)
                        .font(.caption2.weight(needsAttention || isWorking ? .medium : .regular))
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(agent.name)
        .accessibilityValue(summary)
        .accessibilityHint("Opens Main Chat")
        .accessibilityIdentifier("sidebar-agent-\(agent.id)")
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contextMenu {
            orbitalContextMenu(
                agent: agent,
                profile: profile,
                isPinned: isPinned,
                isCodexConnector: isCodexConnector
            )
        }
    }

    @ViewBuilder
    private func orbitalContextMenu(
        agent: WorkspaceAgent,
        profile: RemoteProfile?,
        isPinned: Bool,
        isCodexConnector: Bool
    ) -> some View {
        Button("Edit profile photo", systemImage: "person.crop.circle") {
            editingPhoto = agent
        }
        .accessibilityIdentifier("edit-agent-photo")

        if !isCodexConnector {
            Button("New thread", systemImage: "square.and.pencil") {
                focusedAgentID = agent.id
                workspace.presentNewThread(workspaceID: agent.id)
            }
        }

        if workspace.canOpenTerminal(for: agent.id) {
            Button("Open terminal", systemImage: "terminal") {
                focusedAgentID = agent.id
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

    // MARK: - Floating Focused Agent Quick-Bar

    private func focusedAgentDock(
        agent: WorkspaceAgent,
        allAgents: [WorkspaceAgent],
        needsAttention: Bool,
        isWorking: Bool
    ) -> some View {
        let isDemo = agent.connector == "Demo"
        let status = workspace.connectionStatus(for: agent.id)
        let isCodexConnector = agent.id == WorkspaceRoute.codexConnector.workspace
        let subtitle = dockSubtitle(agent: agent, isDemo: isDemo, status: status, needsAttention: needsAttention, isWorking: isWorking)

        return HStack(spacing: 10) {
            if allAgents.count > 1 {
                Menu {
                    ForEach(allAgents) { candidate in
                        Button {
                            focusedAgentID = candidate.id
                        } label: {
                            if candidate.id == agent.id {
                                Label(candidate.name, systemImage: "checkmark")
                            } else {
                                Text(candidate.name)
                            }
                        }
                    }
                } label: {
                    dockIdentity(agent: agent, subtitle: subtitle, showChevron: true)
                }
                .accessibilityLabel("Switch quick actions agent")
            } else {
                dockIdentity(agent: agent, subtitle: subtitle, showChevron: false)
            }

            Spacer(minLength: 4)

            if !isCodexConnector {
                HStack(spacing: 6) {
                    if workspace.canOpenTerminal(for: agent.id) {
                        Button {
                            workspace.openTerminal(for: agent.id)
                        } label: {
                            Text("Terminal")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.ink.opacity(0.9))
                                .padding(.horizontal, 11)
                                .frame(height: 32)
                                .background(Color.white.opacity(0.055), in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open terminal on \(agent.name)")
                        .accessibilityIdentifier("agent-open-terminal-\(agent.id)")
                    }

                    Button {
                        workspace.presentNewThread(workspaceID: agent.id)
                    } label: {
                        RiptideIcon(glyph: .plus, size: 14, weight: 1.75)
                            .foregroundStyle(ChatTheme.ink.opacity(0.9))
                            .frame(width: 32, height: 32)
                            .background(Color.white.opacity(0.055), in: Circle())
                            .overlay {
                                Circle()
                                    .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                    .allowsHitTesting(false)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New thread in \(agent.name)")
                    .accessibilityIdentifier("agent-new-thread-\(agent.id)")

                    Button {
                        workspace.openMainChat(agent.id)
                    } label: {
                        Text("Open")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.background)
                            .padding(.horizontal, 13)
                            .frame(height: 32)
                            .background(ChatTheme.sidebarAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(agent.name) chat")
                    .accessibilityIdentifier("agent-dock-open-\(agent.id)")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(ChatTheme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, ChatTheme.gutter)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(
            LinearGradient(
                stops: [
                    .init(color: ChatTheme.background.opacity(0.0), location: 0.0),
                    .init(color: ChatTheme.background.opacity(0.86), location: 0.28),
                    .init(color: ChatTheme.background, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func dockIdentity(agent: WorkspaceAgent, subtitle: String, showChevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(agent.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(1)
                if showChevron {
                    RiptideIcon(glyph: .chevronDown, size: 10, weight: 1.65)
                        .foregroundStyle(ChatTheme.muted)
                }
            }
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(ChatTheme.muted)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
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
        working: Set<String>
    ) -> [WorkspaceAgent] {
        // Keep stable visual order while letting pinned / urgent / working agents rise naturally
        agents.sorted { lhs, rhs in
            let lScore = priorityScore(lhs, urgent: urgent, working: working)
            let rScore = priorityScore(rhs, urgent: urgent, working: working)
            if lScore != rScore { return lScore > rScore }
            return false
        }
    }

    private func priorityScore(_ agent: WorkspaceAgent, urgent: Set<String>, working: Set<String>) -> Int {
        var score = 0
        if workspace.favorites.contains(agent.id) { score += 4 }
        if urgent.contains(agent.id) { score += 3 }
        if working.contains(agent.id) { score += 2 }
        if agent.id == "hermes" { score += 1 }
        return score
    }

    private func resolveFocusedAgent(
        from agents: [WorkspaceAgent],
        urgent: Set<String>,
        working: Set<String>
    ) -> WorkspaceAgent? {
        if let focusedAgentID, let match = agents.first(where: { $0.id == focusedAgentID }) {
            return match
        }
        // Prefer Hermes or the highest-priority active agent with terminal support
        if let hermes = agents.first(where: { $0.id == "hermes" }) {
            return hermes
        }
        if let urgentAgent = agents.first(where: { urgent.contains($0.id) }) {
            return urgentAgent
        }
        if let workingAgent = agents.first(where: { working.contains($0.id) }) {
            return workingAgent
        }
        return agents.first
    }

    private func chunkedPairs(_ agents: [WorkspaceAgent]) -> [[WorkspaceAgent]] {
        var result: [[WorkspaceAgent]] = []
        var idx = 0
        while idx < agents.count {
            let end = min(idx + 2, agents.count)
            result.append(Array(agents[idx..<end]))
            idx = end
        }
        return result
    }

    private func orbDiameter(
        index: Int,
        totalCount: Int,
        needsAttention: Bool,
        isWorking: Bool,
        isPinned: Bool
    ) -> CGFloat {
        if totalCount == 1 { return 104 }
        let base: CGFloat = totalCount <= 4 ? 76 : 64
        if needsAttention || isWorking { return base + 8 }
        if isPinned || index == 0 { return base + 4 }
        if index >= 3 { return max(56, base - 8) }
        return base
    }

    private func shortOrbStatus(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        isWorking: Bool
    ) -> String {
        if needsAttention { return "Needs you" }
        if isWorking { return "Working" }
        if isDemo { return "Demo" }
        switch status {
        case .connected: return "Ready"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        }
    }

    private func orbStatusColor(
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        isWorking: Bool
    ) -> Color {
        if needsAttention { return ChatTheme.attention }
        if isWorking { return ChatTheme.sidebarAccent }
        if isDemo { return ChatTheme.muted }
        switch status {
        case .connected: return ChatTheme.muted
        case .connecting, .reconnecting: return ChatTheme.attention
        case .offline: return ChatTheme.warning
        }
    }

    private func dockSubtitle(
        agent: WorkspaceAgent,
        isDemo: Bool,
        status: HeaderConnectionStatus,
        needsAttention: Bool,
        isWorking: Bool
    ) -> String {
        if needsAttention { return "Needs your attention" }
        if isWorking { return "Working live" }
        if isDemo { return "Demo agent" }
        return "\(agent.connector) · \(status.statusLabel)"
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

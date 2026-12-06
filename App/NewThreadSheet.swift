import RiptideCore
import SwiftUI

struct NewThreadSheet: View {
    let initialWorkspaceID: String?

    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @FocusState private var promptFocused: Bool

    @State private var selectedAgentID: String?
    @State private var useMainChat = false
    @State private var prompt = ""
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(initialWorkspaceID: String? = nil) {
        self.initialWorkspaceID = initialWorkspaceID
    }

    private var availableAgents: [WorkspaceAgent] {
        workspace.rosterAgents().filter { $0.id != WorkspaceRoute.codexConnector.workspace }
    }

    private var activeAgentID: String? {
        if let selectedAgentID, availableAgents.contains(where: { $0.id == selectedAgentID }) {
            return selectedAgentID
        }
        if let initialWorkspaceID, availableAgents.contains(where: { $0.id == initialWorkspaceID }) {
            return initialWorkspaceID
        }
        return availableAgents.first?.id
    }

    private var trimmedPrompt: String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        NavigationStack {
            Group {
                if availableAgents.isEmpty {
                    ContentUnavailableView(
                        "No agents available",
                        systemImage: "person.crop.circle.badge.questionmark",
                        description: Text("Pair an agent before starting a new thread.")
                    )
                    .foregroundStyle(ChatTheme.muted)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            agentSection
                            modeSection
                            promptSection
                            if let errorMessage {
                                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(ChatTheme.warning)
                                    .accessibilityIdentifier("new-thread-error")
                            }
                        }
                        .padding(.horizontal, ChatTheme.gutter)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        submitBar
                    }
                }
            }
            .background(ChatTheme.background.ignoresSafeArea())
            .navigationTitle("New thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isCreating)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ChatTheme.background)
        .interactiveDismissDisabled(isCreating)
        .accessibilityIdentifier("new-thread-sheet")
        .onAppear {
            if selectedAgentID == nil {
                selectedAgentID = activeAgentID
            }
        }
        .task {
            guard !availableAgents.isEmpty else { return }
            promptFocused = true
        }
    }

    private var agentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Agent")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.muted)
                .accessibilityAddTraits(.isHeader)

            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(availableAgents) { agent in
                        let isSelected = agent.id == activeAgentID
                        let connectionStatus = workspace.connectionStatus(for: agent.id)
                        Button {
                            selectedAgentID = agent.id
                            errorMessage = nil
                        } label: {
                            HStack(spacing: 8) {
                                AgentAvatar(agent: agent, size: 26)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(agent.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(ChatTheme.ink)
                                        .lineLimit(1)
                                    HStack(spacing: 4) {
                                        ConnectionStatusDot(status: connectionStatus, size: 6)
                                            .accessibilityHidden(true)
                                        Text(connectionStatus.isConnected ? agent.connector : connectionStatus.statusLabel)
                                            .font(.caption2)
                                            .foregroundStyle(ChatTheme.muted)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(
                                isSelected ? ChatTheme.sidebarAccent.opacity(0.14) : ChatTheme.surface,
                                in: RoundedRectangle(cornerRadius: 14)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 14)
                                    .strokeBorder(
                                        isSelected ? ChatTheme.sidebarAccent : ChatTheme.border,
                                        lineWidth: isSelected ? 1.25 : 0.5
                                    )
                                    .allowsHitTesting(false)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isCreating)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityIdentifier("new-thread-agent-\(agent.id)")
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private var modeSection: some View {
        Picker("Chat mode", selection: $useMainChat) {
            Text("New side chat").tag(false)
            Text("Main chat").tag(true)
        }
        .pickerStyle(.segmented)
        .disabled(isCreating)
        .accessibilityIdentifier("new-thread-mode")
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Prompt")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.muted)
                .accessibilityAddTraits(.isHeader)

            TextField(
                "What should we work on?",
                text: $prompt,
                prompt: Text("What should we work on?").foregroundStyle(ChatTheme.muted),
                axis: .vertical
            )
            .font(.body)
            .foregroundStyle(ChatTheme.ink)
            .tint(ChatTheme.sidebarAccent)
            .lineLimit(3...8)
            .focused($promptFocused)
            .disabled(isCreating)
            .padding(14)
            .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(
                        promptFocused ? ChatTheme.sidebarAccent.opacity(0.6) : ChatTheme.border,
                        lineWidth: promptFocused ? 1 : 0.5
                    )
                    .allowsHitTesting(false)
            }
            .accessibilityIdentifier("new-thread-prompt")
        }
    }

    private var submitBar: some View {
        VStack(spacing: 0) {
            Divider()
                .overlay(ChatTheme.sidebarDivider)
                .accessibilityHidden(true)

            Button {
                startThread()
            } label: {
                HStack(spacing: 8) {
                    if isCreating {
                        ProgressView()
                            .controlSize(.small)
                            .tint(ChatTheme.background)
                    } else {
                        Image(systemName: trimmedPrompt == nil ? "plus.bubble" : "arrow.up.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    Text(isCreating ? "Starting…" : trimmedPrompt == nil ? "Start empty chat" : "Start thread")
                        .font(.body.weight(.semibold))
                }
                .foregroundStyle(ChatTheme.background)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 50)
                .background(
                    (activeAgentID == nil || isCreating) ? ChatTheme.sidebarAccent.opacity(0.5) : ChatTheme.sidebarAccent,
                    in: RoundedRectangle(cornerRadius: 16)
                )
            }
            .buttonStyle(.plain)
            .disabled(activeAgentID == nil || isCreating)
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.vertical, 12)
            .accessibilityIdentifier("new-thread-submit")
        }
        .background(ChatTheme.background)
    }

    private func startThread() {
        guard !isCreating, let agentID = activeAgentID else { return }
        promptFocused = false
        errorMessage = nil
        isCreating = true
        let initialPrompt = trimmedPrompt
        let openMain = useMainChat
        Task {
            let created = await workspace.createAndOpenThread(
                in: agentID,
                initialPrompt: initialPrompt,
                useMainChat: openMain
            )
            isCreating = false
            if created {
                dismiss()
            } else {
                errorMessage = "Couldn’t start a thread right now. Check the connection and try again."
            }
        }
    }
}

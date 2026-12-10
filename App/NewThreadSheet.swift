import RiptideCore
import SwiftUI

struct NewThreadSheet: View {
    let initialWorkspaceID: String?

    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @FocusState private var promptFocused: Bool

    @State private var selectedAgentID: String?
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

    private var activeAgentName: String {
        availableAgents.first(where: { $0.id == activeAgentID })?.name ?? "we"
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
                        VStack(alignment: .leading, spacing: 20) {
                            agentSection
                            promptSection
                            if let errorMessage {
                                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(ChatTheme.warning)
                                    .accessibilityIdentifier("new-thread-error")
                            }
                        }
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
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(availableAgents) { agent in
                    let isSelected = agent.id == activeAgentID
                    Button {
                        selectedAgentID = agent.id
                        errorMessage = nil
                    } label: {
                        HStack(spacing: 8) {
                            AgentAvatar(agent: agent, size: 26)
                            Text(agent.name)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? ChatTheme.ink : ChatTheme.muted)
                                .lineLimit(1)
                        }
                        .padding(.leading, 7)
                        .padding(.trailing, 14)
                        .padding(.vertical, 7)
                        .background(
                            isSelected ? ChatTheme.raised : ChatTheme.surface,
                            in: Capsule()
                        )
                        .overlay {
                            if isSelected {
                                Capsule()
                                    .strokeBorder(ChatTheme.sidebarAccent.opacity(0.38), lineWidth: 0.75)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isCreating)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("new-thread-agent-\(agent.id)")
                }
            }
            .padding(.horizontal, ChatTheme.gutter)
        }
    }

    private var promptSection: some View {
        let placeholder = activeAgentID != nil
            ? "What should \(activeAgentName) work on?"
            : "What should we work on?"

        return TextField(
            placeholder,
            text: $prompt,
            prompt: Text(placeholder).foregroundStyle(ChatTheme.muted),
            axis: .vertical
        )
        .font(.body)
        .foregroundStyle(ChatTheme.ink)
        .tint(ChatTheme.sidebarAccent)
        .lineLimit(4...8)
        .focused($promptFocused)
        .disabled(isCreating)
        .padding(16)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, ChatTheme.gutter)
        .accessibilityIdentifier("new-thread-prompt")
    }

    private var submitBar: some View {
        Button {
            startThread()
        } label: {
            HStack(spacing: 8) {
                if isCreating {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChatTheme.background)
                } else {
                    RiptideIcon(glyph: trimmedPrompt == nil ? .compose : .arrowUp, size: 15, weight: 1.85)
                }
                Text(isCreating ? "Starting…" : trimmedPrompt == nil ? "Start chat" : "Start thread")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(ChatTheme.background)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 50)
            .background(
                (activeAgentID == nil || isCreating) ? ChatTheme.sidebarAccent.opacity(0.45) : ChatTheme.sidebarAccent,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .disabled(activeAgentID == nil || isCreating)
        .padding(.horizontal, ChatTheme.gutter)
        .padding(.vertical, 12)
        .background(ChatTheme.background)
        .accessibilityIdentifier("new-thread-submit")
    }

    private func startThread() {
        guard !isCreating, let agentID = activeAgentID else { return }
        promptFocused = false
        errorMessage = nil
        isCreating = true
        let initialPrompt = trimmedPrompt
        Task {
            let created = await workspace.createAndOpenThread(
                in: agentID,
                initialPrompt: initialPrompt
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

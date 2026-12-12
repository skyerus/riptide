import RiptideCore
import SwiftUI

@MainActor @Observable
final class CodexChatActions {
    var renameChat: WorkspaceVisit?
    var newName = ""
    var archiveChat: WorkspaceVisit?
    var archivePresented = false
    var failure: String?

    func rename(_ chat: WorkspaceVisit) {
        renameChat = chat
        newName = chat.title
    }

    func archive(_ chat: WorkspaceVisit) {
        archiveChat = chat
        archivePresented = true
    }

    func perform(_ action: CodexChatAction, chat: WorkspaceChatID, workspace: WorkspaceState,
                 openFork: @escaping (String) -> Void) {
        Task {
            do {
                let result = try await workspace.performCodexChatAction(action, chat: chat)
                if case .fork = action, let result { openFork(result.id) }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct CodexChatActionButtons: View {
    let chat: WorkspaceVisit
    let actions: CodexChatActions
    let openFork: (String) -> Void
    @Environment(WorkspaceState.self) private var workspace

    var body: some View {
        if workspace.isCodexArchived(chat.id) {
            Button("Restore chat", systemImage: "arrow.uturn.backward") { perform(.restore) }
                .disabled(workspace.managingCodexChats.contains(chat.id))
                .accessibilityIdentifier("restore-codex-chat")
        } else {
            Button("Rename chat", systemImage: "pencil") { actions.rename(chat) }
                .disabled(workspace.managingCodexChats.contains(chat.id))
                .accessibilityIdentifier("rename-codex-chat")
            Button("Fork chat", systemImage: "arrow.triangle.branch") { perform(.fork) }
                .disabled(workspace.managingCodexChats.contains(chat.id))
                .accessibilityIdentifier("fork-codex-chat")
            if chat.attachedTo == nil, let pins = workspace.pinnedCodexChatIDs(for: chat.id.workspace) {
                let pinned = pins.contains(chat.id.chat)
                Button(pinned ? "Unpin chat" : "Pin chat", systemImage: pinned ? "pin.slash" : "pin") {
                    perform(.pin(!pinned))
                }
                .disabled(workspace.managingCodexChats.contains(chat.id))
                .accessibilityIdentifier("pin-codex-chat")
            }
            Button("Archive chat", systemImage: "archivebox", role: .destructive) { actions.archive(chat) }
                .disabled(workspace.managingCodexChats.contains(chat.id) || !workspace.canArchiveCodexChat(chat.id))
                .accessibilityIdentifier("archive-codex-chat")
        }
    }

    private func perform(_ action: CodexChatAction) {
        actions.perform(action, chat: chat.id, workspace: workspace, openFork: openFork)
    }
}

struct CodexChatActionPrompts: ViewModifier {
    @Bindable var actions: CodexChatActions
    var restoresOnDesktop = false
    @Environment(WorkspaceState.self) private var workspace

    func body(content: Content) -> some View {
        content
            .sheet(item: $actions.renameChat) { chat in
                NavigationStack {
                    Form {
                        TextField("Chat name", text: $actions.newName)
                            .accessibilityIdentifier("codex-chat-new-name")
                            .onSubmit { rename(chat) }
                    }
                    .moonpoolList()
                    .navigationTitle("Rename chat")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { actions.renameChat = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") { rename(chat) }
                                .disabled(actions.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .alert("Archive chat?", isPresented: $actions.archivePresented, presenting: actions.archiveChat) { chat in
                Button("Archive", role: .destructive) { apply(.archive, to: chat) }
                Button("Cancel", role: .cancel) {}
            } message: { chat in
                if restoresOnDesktop {
                    Text("You can restore “\(chat.title)” in Codex on your computer.")
                } else {
                    Text("You can restore “\(chat.title)” from Archived chats.")
                }
            }
            .alert("Couldn’t update chat", isPresented: Binding(
                get: { actions.failure != nil }, set: { if !$0 { actions.failure = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actions.failure ?? "")
            }
    }

    private func rename(_ chat: WorkspaceVisit) {
        let title = actions.newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        actions.renameChat = nil
        apply(.rename(title), to: chat)
    }

    private func apply(_ action: CodexChatAction, to chat: WorkspaceVisit) {
        actions.perform(action, chat: chat.id, workspace: workspace) { _ in }
    }
}

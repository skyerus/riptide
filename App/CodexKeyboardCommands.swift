import SwiftUI

struct CodexKeyboardActions {
    var newChat: (() -> Void)?
    var switchChat: (() -> Void)?
    var rename: (() -> Void)?
    var togglePin: (() -> Void)?
    var archive: (() -> Void)?
    var review: (() -> Void)?
}

extension FocusedValues {
    @Entry var codexKeyboardActions: CodexKeyboardActions?
}

struct CodexKeyboardCommands: Commands {
    @FocusedValue(\.codexKeyboardActions) private var actions

    var body: some Commands {
        CommandMenu("Codex Chat") {
            command("New Chat", key: "n", modifiers: .command, action: actions?.newChat)
            command("Switch Chat", key: "k", action: actions?.switchChat)
            command("Rename Chat", key: "r", action: actions?.rename)
            command("Pin or Unpin Chat", key: "p", action: actions?.togglePin)
            command("Archive Chat", key: "a", action: actions?.archive)
            command("Review Changes", key: "g", action: actions?.review)
        }
    }

    private func command(_ title: String, key: KeyEquivalent, modifiers: EventModifiers = [.command, .shift],
                         action: (() -> Void)?) -> some View {
        Button(title) { action?() }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(action == nil)
    }
}

import SwiftUI

struct CodexPromptEditTarget: Equatable, Identifiable {
    let turnID: String
    let messageID: String
    let text: String

    var id: String { messageID }
}

struct CodexPromptEditSheet: View {
    @State private var text: String
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    let addToDraft: (String) throws -> Void

    init(text: String, addToDraft: @escaping (String) throws -> Void) {
        _text = State(initialValue: text)
        self.addToDraft = addToDraft
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 140)
                        .accessibilityLabel("Prompt")
                        .accessibilityIdentifier("codex-prompt-edit-text")
                } footer: {
                    Text("The original prompt stays in this chat. Review the revision in the composer before sending it as a follow-up.")
                }
                if let issue {
                    Text(issue).foregroundStyle(.secondary)
                }
            }
            .moonpoolList()
            .navigationTitle("Revise as follow-up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add to draft") {
                        do { try addToDraft(text) }
                        catch { issue = error.localizedDescription }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("codex-prompt-edit-open")
                }
            }
        }
    }
}

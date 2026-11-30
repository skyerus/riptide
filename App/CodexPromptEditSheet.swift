import RiptideCore
import SwiftUI

struct CodexPromptEditTarget: Equatable, Identifiable {
    let turnID: String
    let messageID: String
    let text: String

    var id: String { messageID }
}

struct CodexPromptEditSheet: View {
    @State private var text: String
    @State private var opening = false
    @State private var issue: String?
    @State private var creationUnconfirmed = false
    @Environment(\.dismiss) private var dismiss

    let openDraft: (String) async throws -> Void

    init(text: String, openDraft: @escaping (String) async throws -> Void) {
        _text = State(initialValue: text)
        self.openDraft = openDraft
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
                    Text("The new chat starts before this prompt. Review the draft there, then tap Send.")
                }
                if let issue {
                    Text(issue).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Edit in new chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(opening)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(opening ? "Opening…" : "Open new chat") {
                        let draft = text
                        opening = true
                        issue = nil
                        Task {
                            defer { opening = false }
                            do {
                                try await openDraft(draft)
                            } catch {
                                issue = error.localizedDescription
                                creationUnconfirmed = (error as? CodexLiveError) == .promptEditForkUnconfirmed
                            }
                        }
                    }
                    .disabled(opening || creationUnconfirmed || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("codex-prompt-edit-open")
                }
            }
        }
        .interactiveDismissDisabled(opening)
    }
}

import RiptideCore
import SwiftUI
import UIKit

struct LinkedReplySource: Identifiable {
    let parent: WorkspaceChatID
    let id: String
    let text: String
}

struct LinkedReplySheet: View {
    let source: LinkedReplySource
    let openDraft: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedText: String?
    @State private var opening = false
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading) {
                ReplyQuoteSelector(text: source.text, selection: $selectedText)
                    .padding(.horizontal)
                if let issue {
                    Text(issue).font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal)
                }
            }
            .navigationTitle("Ask in linked chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(opening)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selectedText == nil ? "Quote reply" : "Quote selection") {
                        let quote = selectedText ?? source.text
                        opening = true
                        issue = nil
                        Task {
                            defer { opening = false }
                            do { try await openDraft(quote) }
                            catch { issue = error.localizedDescription }
                        }
                    }
                    .disabled(opening)
                    .accessibilityIdentifier("open-linked-reply-draft")
                }
            }
        }
        .interactiveDismissDisabled(opening)
    }
}

private struct ReplyQuoteSelector: UIViewRepresentable {
    let text: String
    @Binding var selection: String?

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.accessibilityIdentifier = "linked-reply-text"
        view.accessibilityHint = "Select the part of the reply to quote."
        view.text = text
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.selection = $selection
        if view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var selection: Binding<String?>

        init(selection: Binding<String?>) { self.selection = selection }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard let text = textView.text, let range = Range(textView.selectedRange, in: text), !range.isEmpty else {
                selection.wrappedValue = nil
                return
            }
            let value = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            selection.wrappedValue = value.isEmpty ? nil : value
        }
    }
}

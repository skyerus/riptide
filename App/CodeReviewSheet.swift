import RiptideCore
import SwiftUI

struct CodeReviewButton: View {
    enum Source {
        case turn(String)
        case fileChange(CodexFileChange)
    }

    let source: Source
    var title = "Review changes"
    let attach: ([CodeReviewDiff.Comment]) -> Void
    let readSource: (CodeReviewDiff.File) async throws -> CodeReviewSource
    let attachSource: (CodeReviewSource) -> Void

    @State private var review: Presentation?

    var body: some View {
        Button(title, systemImage: "doc.text.magnifyingglass") {
            switch source {
            case .turn(let patch): review = Presentation(diff: CodeReviewDiff(patch), source: patch)
            case .fileChange(let change): review = Presentation(diff: change.diff, source: nil)
            }
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("open-code-review")
        .sheet(item: $review) { review in
            CodeReviewSheet(diff: review.diff, source: review.source, attach: attach,
                            readSource: readSource, attachSource: attachSource)
        }
    }

    private struct Presentation: Identifiable {
        let id = UUID()
        let diff: CodeReviewDiff
        let source: String?
    }
}

private struct ReviewLine: Identifiable {
    struct ID: Hashable {
        let file: Int
        let offset: Int
    }

    let id: ID
    let location: CodeReviewDiff.Location
}

private struct ReviewDraft: Identifiable {
    let id: ReviewLine.ID
    let comment: CodeReviewDiff.Comment
}

private struct CodeReviewSheet: View {
    let diff: CodeReviewDiff
    let source: String?
    let attach: ([CodeReviewDiff.Comment]) -> Void
    let readSource: (CodeReviewDiff.File) async throws -> CodeReviewSource
    let attachSource: (CodeReviewSource) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var wrapLines = true
    @State private var drafts: [ReviewDraft] = []
    @State private var editing: ReviewLine?
    @State private var confirmDiscard = false

    var body: some View {
        NavigationStack {
            overview
                .moonpoolList()
                .navigationTitle("Changed files")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            if drafts.isEmpty { dismiss() } else { confirmDiscard = true }
                        }
                    }
                    if let source {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Copy diff", systemImage: "document.on.document") {
                                UIPasteboard.general.string = source
                            }
                        }
                    }
                }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !drafts.isEmpty {
                Button {
                    attach(drafts.map(\.comment))
                    dismiss()
                } label: {
                    Label("Add to chat draft", systemImage: "text.bubble")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("attach-review-comments")
                .padding()
                .background(.bar)
            }
        }
        .sheet(item: $editing) { line in
            let current = drafts.first { $0.id == line.id }?.comment
            ReviewCommentEditor(location: line.location, initial: current) { comment in
                if let index = drafts.firstIndex(where: { $0.id == line.id }) {
                    if let comment { drafts[index] = ReviewDraft(id: line.id, comment: comment) }
                    else { drafts.remove(at: index) }
                } else if let comment {
                    drafts.append(ReviewDraft(id: line.id, comment: comment))
                }
            }
        }
        .interactiveDismissDisabled(!drafts.isEmpty)
        .confirmationDialog("Discard review comments?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard comments", role: .destructive) { dismiss() }
            Button("Keep reviewing", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var overview: some View {
        if diff.files.isEmpty, let source {
            ScrollView { DiffPreview(source: source).padding() }
        } else {
            List {
                ForEach(diff.files) { file in
                    NavigationLink {
                        ReviewFileScreen(
                            file: file, wrapLines: $wrapLines, drafts: $drafts, edit: { editing = $0 },
                            readSource: { try await readSource(file) },
                            attachSource: { fileSource in
                                attachSource(fileSource)
                                if drafts.isEmpty { dismiss() }
                            }
                        )
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: file.path)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(3)
                                if let old = file.oldPath, let new = file.newPath, old != new {
                                    Text("From \(old)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 4)
                            ChangeCounts(file: file)
                        }
                    }
                    .accessibilityIdentifier("code-review-file-\(file.id)")
                }
                if diff.truncated {
                    Text(source == nil ? "This patch is too large to show in full." : "Copy the diff to see the full patch.")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }
            }
            .accessibilityIdentifier("code-review-files")
        }
    }
}

private struct ChangeCounts: View {
    let file: CodeReviewDiff.File

    var body: some View {
        HStack(spacing: 6) {
            Text("+\(file.additions)").foregroundStyle(DiffLineStyle.foreground(.addition))
            Text("−\(file.deletions)").foregroundStyle(DiffLineStyle.foreground(.deletion))
        }
        .font(.caption.monospacedDigit())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(file.additions) additions, \(file.deletions) deletions")
    }
}

private struct ReviewFileScreen: View {
    let file: CodeReviewDiff.File
    @Binding var wrapLines: Bool
    @Binding var drafts: [ReviewDraft]
    let edit: (ReviewLine) -> Void
    let readSource: () async throws -> CodeReviewSource
    let attachSource: (CodeReviewSource) -> Void

    @State private var expanded = true
    @ScaledMetric(relativeTo: .caption) private var gutter: CGFloat = 39

    var body: some View {
        Group {
            if file.lines.isEmpty {
                ContentUnavailableView("No patch lines", systemImage: "doc.text")
            } else if expanded {
                GeometryReader { layout in
                    ScrollView(wrapLines ? .vertical : [.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(file.lines.indices, id: \.self) { index in
                                row(file.lines[index], index: index)
                            }
                        }
                        .frame(minWidth: layout.size.width, alignment: .leading)
                        .padding(.vertical, 8)
                    }
                }
                .accessibilityIdentifier("code-review-patch")
            } else {
                Button("Expand patch", systemImage: "chevron.down") { expanded = true }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("expand-code-review-patch")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .moonpoolList()
        .navigationTitle(file.path.split(separator: "/").last.map(String.init) ?? file.path)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    ReviewSourceScreen(file: file, wrapLines: $wrapLines,
                                       readSource: readSource, attachSource: attachSource)
                } label: {
                    Label("View full source", systemImage: "doc.text")
                }
                .accessibilityIdentifier("view-code-review-source")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Diff options", systemImage: "ellipsis.circle") {
                    Toggle("Wrap lines", isOn: $wrapLines)
                        .accessibilityIdentifier("wrap-code-review-lines")
                    if !file.lines.isEmpty {
                        Button(expanded ? "Collapse patch" : "Expand patch",
                               systemImage: expanded ? "chevron.up" : "chevron.down") {
                            expanded.toggle()
                        }
                    }
                }
                .accessibilityIdentifier("code-review-options")
            }
        }
    }

    @ViewBuilder
    private func row(_ line: UnifiedDiff.Line, index: Int) -> some View {
        let id = ReviewLine.ID(file: file.id, offset: index)
        let existing = drafts.first { $0.id == id }?.comment
        if let location = file.location(for: line) {
            Button {
                edit(ReviewLine(id: id, location: location))
            } label: {
                lineContent(line, comment: existing, editable: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(location.side.rawValue) line \(location.line), \(line.text.prefix(160))")
            .accessibilityHint(existing == nil ? "Add a review comment" : "Edit your review comment")
            .accessibilityIdentifier("code-review-line-\(location.side.rawValue)-\(location.line)")
        } else {
            lineContent(line, comment: nil, editable: false)
        }
    }

    private func lineContent(_ line: UnifiedDiff.Line, comment: CodeReviewDiff.Comment?, editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: comment == nil ? "plus.bubble" : "text.bubble.fill")
                    .opacity(editable ? 1 : 0)
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                lineNumber(line.oldNumber)
                lineNumber(line.newNumber)
                Text(verbatim: line.text.replacingOccurrences(of: "\t", with: "    "))
                    .fixedSize(horizontal: !wrapLines, vertical: true)
                    .padding(.horizontal, 8)
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(DiffLineStyle.foreground(line.kind))
            if let comment {
                Text(verbatim: comment.text)
                    .font(.footnote)
                    .padding(.leading, 30)
                    .padding(.trailing, 8)
                    .padding(.vertical, 4)
            }
        }
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: editable ? 32 : nil, alignment: .leading)
        .background(DiffLineStyle.background(line.kind))
        .contentShape(Rectangle())
    }

    private func lineNumber(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .foregroundStyle(.secondary)
            .frame(minWidth: gutter, alignment: .trailing)
            .accessibilityHidden(true)
    }
}

private struct ReviewSourceScreen: View {
    let file: CodeReviewDiff.File
    @Binding var wrapLines: Bool
    let readSource: () async throws -> CodeReviewSource
    let attachSource: (CodeReviewSource) -> Void

    @State private var source: CodeReviewSource?
    @State private var failure: String?
    @State private var attempt = 0
    @State private var attached = false

    var body: some View {
        Group {
            if let source {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: source.path)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                        if source.text.isEmpty {
                            Text("This file is empty.").foregroundStyle(.secondary)
                        } else {
                            CodePreview(source: source.text, language: CodePreview.language(for: filename),
                                        wrapLines: wrapLines, highlightByteLimit: CodeReviewSource.byteLimit)
                                .accessibilityIdentifier("code-review-source-text")
                        }
                    }
                    .padding()
                }
                .accessibilityIdentifier("code-review-source")
            } else if let failure {
                ContentUnavailableView {
                    Label("Source unavailable", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(failure)
                } actions: {
                    if file.newPath != nil {
                        Button("Retry") { attempt += 1 }.buttonStyle(.bordered)
                    }
                }
            } else {
                ProgressView("Opening source…")
            }
        }
        .moonpoolList()
        .navigationTitle(filename)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let source {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Source options", systemImage: "ellipsis.circle") {
                        Toggle("Wrap lines", isOn: $wrapLines)
                        Button(attached ? "Added to chat draft" : "Add file to chat draft",
                               systemImage: attached ? "checkmark" : "link") {
                            attached = true
                            attachSource(source)
                        }
                        .disabled(attached)
                        .accessibilityIdentifier("attach-code-review-source")
                    }
                    .accessibilityIdentifier("code-review-source-options")
                }
            }
        }
        .task(id: attempt) {
            failure = nil
            do {
                source = try await readSource()
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    failure = (error as? CodexLiveError)?.errorDescription ?? "The paired host could not open this source file."
                }
            }
        }
    }

    private var filename: String { file.path.split(separator: "/").last.map(String.init) ?? file.path }
}

private struct ReviewCommentEditor: View {
    let location: CodeReviewDiff.Location
    let initial: CodeReviewDiff.Comment?
    let save: (CodeReviewDiff.Comment?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @FocusState private var focused: Bool

    init(location: CodeReviewDiff.Location, initial: CodeReviewDiff.Comment?,
         save: @escaping (CodeReviewDiff.Comment?) -> Void) {
        self.location = location
        self.initial = initial
        self.save = save
        _text = State(initialValue: initial?.text ?? "")
    }

    var body: some View {
        let comment = CodeReviewDiff.Comment(location: location, text: text)
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: location.label).font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("code-review-comment-location")
                TextEditor(text: $text)
                    .accessibilityLabel("Review comment")
                    .accessibilityIdentifier("code-review-comment")
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                if initial != nil {
                    Button("Remove comment", role: .destructive) {
                        save(nil)
                        dismiss()
                    }
                }
            }
            .padding()
            .moonpoolList()
            .navigationTitle("Review comment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save(comment)
                        dismiss()
                    }
                    .disabled(comment == nil)
                    .accessibilityIdentifier("save-code-review-comment")
                }
            }
        }
        .onAppear { focused = true }
        .interactiveDismissDisabled(comment != nil && comment != initial)
    }
}

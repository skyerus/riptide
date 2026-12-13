import RiptideCore
import SwiftUI

struct CodexComposerTools {
    @Binding var selected: [CodexComposerTool]
    let load: () async throws -> CodexComposerToolCatalog
}

struct CodexComposerToolPicker: View {
    let tools: CodexComposerTools
    @State private var catalog: CodexComposerToolCatalog?
    @State private var query = ""
    @State private var failed = false
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let catalog, catalog.skills != nil || catalog.plugins != nil {
                    List {
                        toolSection("Skills", rows: catalog.skills)
                        toolSection("Plugins", rows: catalog.plugins)
                    }
                    .searchable(text: $query)
                } else if failed {
                    ContentUnavailableView {
                        Label("Skills and plugins unavailable", systemImage: "puzzlepiece")
                    } actions: {
                        Button("Retry") { attempt += 1 }
                    }
                } else {
                    List {
                        Section("Skills") {
                            ForEach(0..<3, id: \.self) { index in
                                SkeletonListRow(
                                    showLeadingIcon: true,
                                    showSubtitle: true,
                                    titleWidth: [124, 152, 108][index],
                                    subtitleWidth: [188, 162, 196][index]
                                )
                            }
                        }
                        Section("Plugins") {
                            ForEach(0..<2, id: \.self) { index in
                                SkeletonListRow(
                                    showLeadingIcon: true,
                                    showSubtitle: true,
                                    titleWidth: [136, 114][index],
                                    subtitleWidth: [174, 150][index]
                                )
                            }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading skills and plugins")
                    .accessibilityIdentifier("codex-tools-skeleton")
                }
            }
            .moonpoolList()
            .navigationTitle("Skills and plugins")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: attempt) {
            failed = false
            do {
                let response = try await tools.load()
                try Task.checkCancellation()
                catalog = response
                failed = response.skills == nil && response.plugins == nil
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func toolSection(_ title: String, rows: [CodexComposerTool]?) -> some View {
        Section(title) {
            if let rows {
                let matching = rows.filter { row in
                    query.isEmpty || [row.title, row.label, row.detail ?? ""].contains {
                        $0.localizedStandardContains(query)
                    }
                }
                if matching.isEmpty {
                    Text(query.isEmpty ? "None available in this chat." : "No matches.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(matching) { row in
                        let selected = tools.selected.contains { $0.id == row.id }
                        Button {
                            if selected { tools.selected.removeAll { $0.id == row.id } }
                            else { tools.selected.append(row) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.title)
                                    if let detail = row.detail {
                                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer()
                                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("codex-tool-\(row.kind.rawValue)-\(row.title)")
                    }
                }
            } else {
                Text("Unavailable from this Codex host.").foregroundStyle(.secondary)
            }
        }
    }
}

struct CodexComposerToolStrip: View {
    @Binding var selection: [CodexComposerTool]

    var body: some View {
        if !selection.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(selection) { tool in
                        HStack(spacing: 7) {
                            Text(tool.label).font(.caption.weight(.medium))
                                .lineLimit(1)
                            Button("Remove \(tool.title)", systemImage: "xmark.circle.fill") {
                                selection.removeAll { $0.id == tool.id }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                        }
                        .padding(.leading, 7)
                        .background(ChatTheme.raised, in: .rect(cornerRadius: 9))
                    }
                }
            }
            .scrollIndicators(.hidden)
            .padding(.bottom, 4)
            .accessibilityIdentifier("codex-draft-tools")
        }
    }
}

import RiptideCore
import SwiftUI

struct CodexProjectsScreen: View {
    let hostID: UUID?
    @Environment(WorkspaceState.self) private var workspace
    @State private var disconnecting: CodexProjectConnection?
    @State private var failure: String?

    private var connection: CodexProjectConnection? {
        let hosts = workspace.remotes.codexConnections
        if let hostID { return hosts.first { $0.id == hostID } }
        return hosts.count == 1 ? hosts.first : nil
    }

    var body: some View {
        Group {
            if let connection {
                CodexProjectList(connection: connection)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                disconnectButton(connection)
                            } label: {
                                Label("Codex connection", systemImage: "ellipsis.circle")
                            }
                        }
                    }
            } else if hostID != nil || workspace.remotes.codexConnections.isEmpty {
                ContentUnavailableView("Codex host unavailable", systemImage: "desktopcomputer")
                    .navigationTitle("Codex")
            } else {
                List(workspace.remotes.codexConnections) { host in
                    NavigationLink(value: WorkspaceRoute.codexHost(host.id)) {
                        Label(host.name, systemImage: "desktopcomputer")
                    }
                    .contextMenu { disconnectButton(host) }
                    .accessibilityIdentifier("codex-project-host-\(host.name)")
                }
                .navigationTitle("Codex hosts")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Disconnect this Codex host?", isPresented: Binding(
            get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }
        ), titleVisibility: .visible, presenting: disconnecting) { connection in
            Button("Disconnect", role: .destructive) {
                do {
                    for id in try workspace.remotes.disconnectCodexHost(connection) { workspace.forgot(id.uuidString) }
                    workspace.showSidebar(.agents)
                } catch { failure = error.localizedDescription }
            }
        } message: { _ in
            Text("This removes the host’s pairing from this iPhone. Projects and chats stay on the host.")
        }
        .alert("Couldn’t disconnect Codex", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func disconnectButton(_ connection: CodexProjectConnection) -> some View {
        Button("Disconnect host", systemImage: "link.badge.minus", role: .destructive) { disconnecting = connection }
    }
}

private struct CodexProjectList: View {
    let connection: CodexProjectConnection
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.scenePhase) private var scenePhase
    @State private var catalog: CodexProjectCatalog?
    @State private var loading = true
    @State private var loadGeneration = 0
    @State private var updating = false
    @State private var unavailable = false
    @State private var failure: String?
    @State private var editing: CodexProjectEdit?
    @State private var removing: CodexProject?
    @State private var search = ""

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        List {
            if let catalog {
                let projects = query.isEmpty ? catalog.projects : catalog.projects.filter {
                    $0.name.localizedCaseInsensitiveContains(query) || $0.roots.contains { $0.localizedCaseInsensitiveContains(query) }
                }
                Section {
                    ForEach(projects) { project in
                        Button {
                            openProject(project, fingerprint: catalog.accountFingerprint)
                        } label: {
                            CodexProjectRow(project: project)
                        }
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") { editing = .rename(project) }
                            Button("Remove from Codex", systemImage: "trash", role: .destructive) { removing = project }
                        }
                        .accessibilityIdentifier("codex-project-\(project.id)")
                    }
                    if catalog.projects.isEmpty {
                        Text("There are no projects on this host yet.").foregroundStyle(.secondary)
                    } else if projects.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                } header: { Text(connection.name) }
            }
            if loading {
                Section {
                    ForEach(0..<4, id: \.self) { index in
                        SkeletonListRow(
                            showLeadingIcon: true,
                            showSubtitle: true,
                            titleWidth: [132, 168, 118, 152][index],
                            subtitleWidth: [188, 164, 210, 174][index]
                        )
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading projects")
                .accessibilityIdentifier("codex-projects-skeleton")
            }
            if unavailable {
                Section {
                    Text("This host’s App Server supports workspace paths. Update Codex on the host to browse its projects.")
                        .foregroundStyle(.secondary)
                    if case .legacy(let profile) = connection {
                        Button("Open \(profile.name)", systemImage: "folder") {
                            workspace.open(.codexProject(profile.id.uuidString))
                        }
                    }
                }
            }
            if let failure {
                Section {
                    Text(failure).foregroundStyle(.secondary)
                    Button("Reload projects", systemImage: "arrow.clockwise") { Task { await load() } }
                }
            }
        }
        .moonpoolList()
        .navigationTitle("Projects")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a project")
        .toolbar {
            if catalog != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add project", systemImage: "plus") { editing = .add }
                        .accessibilityIdentifier("codex-add-project")
                }
            }
        }
        .disabled(updating)
        .task(id: scenePhase) {
            if scenePhase == .active { await load() }
        }
        .refreshable { await load() }
        .sheet(item: $editing) { edit in
            if let catalog, let endpoint = try? workspace.remotes.projectEndpoint(
                for: connection, verifiedFingerprint: catalog.accountFingerprint
            ) {
                CodexProjectEditor(edit: edit, endpoint: endpoint) { project in
                    editing = nil
                    workspace.remotes.refreshSavedCodexProjects([project], on: connection.id)
                    Task { await load() }
                }
            }
        }
        .confirmationDialog("Remove project from Codex?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { project in
            Button("Remove project", role: .destructive) { Task { await remove(project) } }
        } message: { project in
            Text("Codex will remove “\(project.name)” from this host. Its chats become unassigned and its folders stay in place.")
        }
    }

    private func openProject(_ project: CodexProject, fingerprint: String) {
        do {
            let id = try workspace.remotes.openCodexProject(project, on: connection, accountFingerprint: fingerprint)
            workspace.open(.codexProject(id.uuidString))
        } catch { failure = error.localizedDescription }
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        loading = catalog == nil
        failure = nil
        defer {
            if loadGeneration == generation { loading = false }
        }
        do {
            let catalog = try await workspace.remotes.projectEndpoint(for: connection).catalog()
            try Task.checkCancellation()
            guard loadGeneration == generation else { return }
            self.catalog = catalog
            unavailable = false
            workspace.remotes.refreshSavedCodexProjects(catalog.projects, on: connection.id)
        } catch CodexLiveError.projectCatalogUnavailable {
            guard loadGeneration == generation, !Task.isCancelled else { return }
            catalog = nil
            unavailable = true
        } catch is CancellationError {
        } catch {
            guard loadGeneration == generation, !Task.isCancelled else { return }
            catalog = nil
            unavailable = false
            failure = error.localizedDescription
        }
    }

    private func remove(_ project: CodexProject) async {
        updating = true
        defer { updating = false }
        do {
            guard let catalog else { return }
            try await workspace.remotes.projectEndpoint(for: connection, verifiedFingerprint: catalog.accountFingerprint).remove(project)
            for id in try workspace.remotes.removeCodexProjectShortcuts(project, on: connection.id) {
                workspace.forgot(id.uuidString)
            }
            await load()
        } catch { failure = error.localizedDescription }
    }
}

struct CodexProjectRow: View {
    let project: CodexProject

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name)
                if let root = project.roots.first {
                    Text(root)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } icon: {
            Image(systemName: "folder")
        }
    }
}

private enum CodexProjectEdit: Identifiable {
    case add
    case rename(CodexProject)

    var id: String { switch self {
        case .add: "add"
        case .rename(let project): project.id
    } }

    var title: String { switch self {
        case .add: "Add project"
        case .rename: "Rename project"
    } }
}

private struct CodexProjectEditor: View {
    let edit: CodexProjectEdit
    let endpoint: CodexProjectEndpoint
    let saved: (CodexProject) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var folder = ""
    @State private var idempotencyKey = UUID()
    @State private var failure: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Project name", text: $name)
                        .accessibilityIdentifier("codex-project-name")
                    if case .add = edit {
                        TextField("Absolute folder path", text: $folder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("codex-project-folder")
                        NavigationLink {
                            CodexProjectFolderPicker(endpoint: endpoint, root: folder.trimmingCharacters(in: .whitespacesAndNewlines)) {
                                folder = $0
                            }
                        } label: {
                            Label("Browse this folder", systemImage: "folder")
                        }
                        .disabled(!folder.hasPrefix("/") || folder == "/")
                    }
                } footer: {
                    if case .add = edit { Text("Enter an existing folder on the Codex host.") }
                }
                if let failure { Text(failure).foregroundStyle(.secondary) }
            }
            .disabled(saving)
            .moonpoolList()
            .navigationTitle(edit.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(saving || CodexProject.validName(name) == nil)
                        .accessibilityIdentifier("codex-save-project")
                }
            }
            .onChange(of: name) { idempotencyKey = UUID() }
            .onChange(of: folder) { idempotencyKey = UUID() }
        }
        .interactiveDismissDisabled(saving)
        .onAppear { if case .rename(let project) = edit { name = project.name } }
    }

    private func save() async {
        saving = true
        failure = nil
        defer { saving = false }
        do {
            switch edit {
            case .add: saved(try await endpoint.add(name: name, folder: folder, idempotencyKey: idempotencyKey))
            case .rename(let project): saved(try await endpoint.rename(project, to: name))
            }
        } catch { failure = error.localizedDescription }
    }
}

private struct CodexProjectFolderPicker: View {
    let endpoint: CodexProjectEndpoint
    let root: String
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var components: [String] = []
    @State private var folders: [String]?
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                if !components.isEmpty {
                    Button("Parent folder", systemImage: "arrow.up") { components.removeLast() }
                }
                if let folders {
                    ForEach(folders, id: \.self) { folder in
                        Button(folder, systemImage: "folder") { components.append(folder) }
                    }
                    if folders.isEmpty { Text("No subfolders").foregroundStyle(.secondary) }
                } else if let failure {
                    Text(failure).foregroundStyle(.secondary)
                } else {
                    ForEach(0..<5, id: \.self) { index in
                        SkeletonListRow(
                            showLeadingIcon: true,
                            showSubtitle: false,
                            titleWidth: [118, 156, 134, 96, 144][index]
                        )
                    }
                }
            } header: {
                Text(([root] + components).joined(separator: "/")).textCase(nil)
            }
        }
        .moonpoolList()
        .navigationTitle("Choose folder")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Use this folder") {
                    select(([root] + components).joined(separator: "/"))
                    dismiss()
                }
                .disabled(folders == nil)
            }
        }
        .task(id: components) {
            folders = nil
            failure = nil
            do {
                let children = try await endpoint.subfolders(in: root, components: components)
                try Task.checkCancellation()
                folders = children
            } catch is CancellationError {
            } catch { failure = error.localizedDescription }
        }
    }
}

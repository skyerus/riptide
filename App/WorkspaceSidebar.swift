import RiptideCore
import SwiftUI
import UIKit

struct WorkspaceSidebar: View {
    let showCodexProjects: () -> Void
    @Environment(WorkspaceState.self) private var workspace
    @State private var editing = false
    @State private var creatingGroup = false

    private var title: String {
        switch workspace.sidebarTab {
        case .inbox: "Inbox"
        case .agents: "Agents"
        case .groups: "Group chats"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header(title: title)
            content
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    WorkspaceTabBar(selected: workspace.sidebarTab)
                }
        }
        .frame(maxWidth: ChatTheme.readingWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ChatTheme.background.ignoresSafeArea())
        .navigationTitle("Workspaces")
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $editing) { WorkspaceEditor().environment(workspace) }
    }

    @ViewBuilder
    private var content: some View {
        switch workspace.sidebarTab {
        case .inbox:
            WorkspaceInboxList().id(workspace.inboxReset)
        case .agents:
            AgentGrid()
        case .groups:
            HermesGroupCatalog(sources: workspace.hermesGroupSources, creating: $creatingGroup)
        }
    }

    private func header(title: String) -> some View {
        HStack(alignment: .center, spacing: 4) {
            Text(title)
                .font(.largeTitle.weight(.semibold))
                .lineLimit(2)
                .layoutPriority(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("sidebar-heading")
            Spacer(minLength: 6)
            if workspace.sidebarTab == .inbox {
                sidebarAction("Notification settings", symbol: "bell") { workspace.showingAlerts = true }
                    .accessibilityIdentifier("inbox-notifications")
            }
            if workspace.sidebarTab == .groups {
                if !workspace.hermesGroupSources.isEmpty {
                    sidebarAction("New group chat", symbol: "plus") { creatingGroup = true }
                        .accessibilityIdentifier("new-hermes-group")
                }
            } else {
                if workspace.sidebarTab == .agents && !workspace.remotes.codexConnections.isEmpty {
                    sidebarAction("Codex projects", symbol: "folder", action: showCodexProjects)
                        .accessibilityIdentifier("open-codex-projects")
                }
                sidebarAction("Manage agents", symbol: "pencil") { editing = true }
                    .accessibilityIdentifier("edit-roster")
            }
        }
        .foregroundStyle(ChatTheme.ink)
        .padding(.leading, ChatTheme.gutter)
        .padding(.trailing, ChatTheme.gutter - 4)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private func sidebarAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.medium))
                .frame(width: 34, height: 34)
                .background(ChatTheme.surface, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct SidebarSectionTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ChatTheme.ink)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 4)
    }
}

extension View {
    func sidebarHeaderStyle() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: ChatTheme.gutter, bottom: 0, trailing: ChatTheme.gutter))
    }

    func sidebarRowStyle(divider: Bool = false) -> some View {
        listRowInsets(EdgeInsets(top: 5, leading: ChatTheme.gutter, bottom: 5, trailing: ChatTheme.gutter))
            .listRowBackground(ChatTheme.background)
            .listRowSeparator(.hidden, edges: .top)
            .listRowSeparator(divider ? .visible : .hidden, edges: .bottom)
            .listRowSeparatorTint(ChatTheme.sidebarDivider, edges: .bottom)
            .alignmentGuide(.listRowSeparatorLeading) { _ in WorkspaceRow.textInset }
    }
}

private struct WorkspaceEditor: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
    @State private var forgetting: RemoteProfile?
    @State private var issue: String?

    private var pins: Binding<[String]> {
        Binding(get: { workspace.demoPins }, set: { workspace.setDemoPins($0) })
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Pair remote", systemImage: "plus") { pairing = true }
                        .accessibilityIdentifier("pair-remote")
                    if !workspace.roster.isEmpty && !workspace.remotes.profiles.isEmpty {
                        Toggle("Show demo agents", isOn: Binding(
                            get: { workspace.showDemoAgents }, set: { workspace.setShowDemoAgents($0) }
                        ))
                    }
                    if let issue { Text(issue).font(.footnote).foregroundStyle(ChatTheme.warning) }
                }
                if !workspace.remotes.profiles.isEmpty {
                    Section("Paired agents") {
                        ForEach(workspace.orderedProfiles) { profile in
                            let id = profile.id.uuidString
                            let pinned = workspace.favorites.contains(id)
                            Menu {
                                Button(pinned ? "Unpin agent" : "Pin agent", systemImage: pinned ? "pin.slash" : "pin") {
                                    workspace.toggleFavorite(id)
                                }
                                Button("Copy workspace ID", systemImage: "doc.on.doc") {
                                    UIPasteboard.general.string = id
                                }
                                Button(profile.codexProjectID == nil ? "Forget remote" : "Remove shortcut",
                                       systemImage: "trash", role: .destructive) { forgetting = profile }
                            } label: {
                                WorkspaceRow(title: profile.name, subtitle: profile.kind.name,
                                             symbol: pinned ? "pin" : "server.rack")
                            }
                        }
                    }
                }
                if !workspace.roster.isEmpty && (workspace.remotes.profiles.isEmpty || workspace.showDemoAgents) {
                    Section {
                        ForEach(pins.wrappedValue, id: \.self) { id in
                            if let agent = workspace.roster.first(where: { $0.target.id == id }) {
                                pinRow(agent.target, pinned: true)
                            }
                        }
                        .onMove { pins.wrappedValue.move(fromOffsets: $0, toOffset: $1) }
                    } header: { Text("Pinned demos") }
                    let remaining = workspace.roster.filter { !pins.wrappedValue.contains($0.target.id) }
                    if !remaining.isEmpty {
                        Section("Available to pin") {
                            ForEach(remaining, id: \.target.id) { model in pinRow(model.target, pinned: false) }
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Manage agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $pairing) { PairRemoteScreen(store: workspace.remotes) }
            .confirmationDialog(forgetting?.codexProjectID == nil ? "Forget this remote?" : "Remove this shortcut?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), titleVisibility: .visible, presenting: forgetting) { profile in
                Button("Forget", role: .destructive) {
                    do {
                        try workspace.remotes.forget(profile)
                        workspace.forgot(profile.id.uuidString)
                        issue = nil
                    } catch { issue = error.localizedDescription }
                    forgetting = nil
                }
            } message: { profile in
                if profile.codexProjectID != nil || workspace.remotes.codexHosts.contains(where: { $0.id == profile.id }) {
                    Text("Riptide removes this shortcut from your agents. The project and its chats stay on the host.")
                } else {
                    Text("Riptide removes the connection and its token from this device. Chats on the host stay in place.")
                }
            }
        }
    }

    private func pinRow(_ agent: AgentTarget, pinned: Bool) -> some View {
        HStack {
            Text(agent.name)
            Spacer()
            Button {
                if pinned { pins.wrappedValue.removeAll { $0 == agent.id } }
                else if pins.wrappedValue.count < 4 { pins.wrappedValue.append(agent.id) }
            } label: {
                Image(systemName: pinned ? "pin.slash" : "pin").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .disabled(!pinned && pins.wrappedValue.count >= 4)
            .accessibilityLabel(pinned ? "Unpin \(agent.name)" : "Pin \(agent.name)")
            .accessibilityIdentifier("\(pinned ? "unpin" : "pin")-\(agent.id)")
        }
    }
}

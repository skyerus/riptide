import RiptideCore
import SwiftUI
import UIKit

struct EnvironmentsScreen: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var pairing = false
    @State private var recovering = false
    @State private var forgetting: RemoteProfile?
    @State private var issue: String?

    private var pairedProfiles: [RemoteProfile] {
        workspace.orderedProfiles.filter { $0.kind != .retiredCodex }
    }

    private var pinnedProfiles: [RemoteProfile] {
        pairedProfiles.filter { workspace.favorites.contains($0.id.uuidString) }
    }

    private var unpinnedProfiles: [RemoteProfile] {
        pairedProfiles.filter { !workspace.favorites.contains($0.id.uuidString) }
    }

    var body: some View {
        List {
            if let issue {
                Section {
                    Text(issue)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.warning)
                        .listRowBackground(ChatTheme.surface)
                }
            }

            if pairedProfiles.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        RiptideIcon(glyph: .environments, size: 28, weight: 1.4)
                            .foregroundStyle(ChatTheme.muted)
                        Text("No paired environments")
                            .font(.headline.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                        Text("Pair a Hermes, OpenClaw, or ACP-compatible host to connect from this device.")
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .listRowBackground(ChatTheme.surface)
                }
            } else {
                if !pinnedProfiles.isEmpty {
                    Section("Pinned") {
                        ForEach(pinnedProfiles) { profile in
                            environmentRow(profile)
                        }
                    }
                }

                if !unpinnedProfiles.isEmpty {
                    Section(pinnedProfiles.isEmpty ? "Paired environments" : "Other environments") {
                        ForEach(unpinnedProfiles) { profile in
                            environmentRow(profile)
                        }
                    }
                }
            }

            Section {
                Button {
                    pairing = true
                } label: {
                    HStack(spacing: 13) {
                        RiptideIcon(glyph: .plus, size: 17, weight: 1.55)
                            .foregroundStyle(ChatTheme.ink.opacity(0.86))
                            .frame(width: 22, height: 22)
                        Text("Pair remote")
                            .foregroundStyle(ChatTheme.ink)
                    }
                }
                .accessibilityIdentifier("environments-pair-remote")
                .listRowBackground(ChatTheme.surface)

                if workspace.remotes.recoverableKeyCount > 0 {
                    let count = workspace.remotes.recoverableKeyCount
                    Button {
                        recovering = true
                    } label: {
                        HStack(spacing: 13) {
                            Image(systemName: "key.horizontal")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                                .frame(width: 22, height: 22)
                            Text("Recover saved connections")
                                .foregroundStyle(ChatTheme.ink)
                            Spacer(minLength: 8)
                            Text("\(count) \(count == 1 ? "key" : "keys")")
                                .font(.subheadline)
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }
                    .accessibilityIdentifier("environments-recover-connections")
                    .listRowBackground(ChatTheme.surface)
                }

                if !pairedProfiles.isEmpty {
                    Button {
                        workspace.reconnectAllWorkspaces()
                    } label: {
                        HStack(spacing: 13) {
                            RiptideIcon(glyph: .reconnect, size: 17, weight: 1.55)
                                .foregroundStyle(ChatTheme.ink.opacity(0.86))
                                .frame(width: 22, height: 22)
                            Text("Reconnect all")
                                .foregroundStyle(ChatTheme.ink)
                        }
                    }
                    .accessibilityIdentifier("environments-reconnect-all")
                    .listRowBackground(ChatTheme.surface)
                }
            } header: {
                Text("Actions")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            } footer: {
                if !pairedProfiles.isEmpty {
                    Text("Riptide keeps paired connections warm in the foreground and automatically reconnects when your network changes.")
                        .foregroundStyle(ChatTheme.muted)
                }
            }

            Section {
                HStack(spacing: 13) {
                    Image(systemName: workspace.remotes.vaultSyncMode == .iCloudKeychain ? "key.icloud" : "key")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .frame(width: 22, height: 22)
                    Text("Saved in Keychain")
                        .foregroundStyle(ChatTheme.ink)
                    Spacer(minLength: 8)
                    Text(workspace.remotes.vaultSyncMode.title)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                }
                .accessibilityIdentifier("environments-keychain-status")
                .listRowBackground(ChatTheme.surface)
            } header: {
                Text("Backup")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            } footer: {
                Text(workspace.remotes.vaultSyncMode.summary)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .navigationTitle("Environments")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Pair remote", systemImage: "plus") {
                    pairing = true
                }
                .accessibilityIdentifier("environments-add-button")
            }
        }
        .refreshable {
            workspace.reconnectAllWorkspaces()
        }
        .sheet(isPresented: $pairing, onDismiss: {
            workspace.warmAllWorkspaces()
        }) {
            PairRemoteScreen(store: workspace.remotes)
        }
        .sheet(isPresented: $recovering, onDismiss: {
            workspace.warmAllWorkspaces()
        }) {
            RecoverConnectionsSheet(store: workspace.remotes)
        }
        .confirmationDialog(
            "Forget this remote?",
            isPresented: Binding(
                get: { forgetting != nil },
                set: { if !$0 { forgetting = nil } }
            ),
            titleVisibility: .visible,
            presenting: forgetting
        ) { profile in
            Button("Forget", role: .destructive) {
                do {
                    try workspace.remotes.forget(profile)
                    workspace.forgot(profile.id.uuidString)
                    issue = nil
                } catch {
                    issue = error.localizedDescription
                }
                forgetting = nil
            }
        } message: { _ in
            Text("Riptide removes the connection and its token from this device. Chats on the host stay in place.")
        }
        .accessibilityIdentifier("environments-screen")
    }

    private func environmentRow(_ profile: RemoteProfile) -> some View {
        let id = profile.id.uuidString
        let status = workspace.connectionStatus(for: id)
        let isPinned = workspace.favorites.contains(id)
        let senderName = workspace.senderName(for: id) ?? profile.senderName
        let agent = workspace.agent(id) ?? WorkspaceAgent(
            id: id,
            name: profile.name,
            connector: profile.kind.name,
            symbol: profile.kind.connectorSymbol
        )

        return HStack(spacing: 12) {
            Button {
                workspace.openMainChat(id)
            } label: {
                HStack(spacing: 12) {
                    AgentAvatar(agent: agent, size: 38)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(profile.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(ChatTheme.ink)
                                .lineLimit(1)

                            Text(profile.kind.name)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(ChatTheme.raised, in: Capsule())
                                .fixedSize(horizontal: true, vertical: false)

                            if let senderName {
                                Label(senderName, systemImage: "person.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(ChatTheme.ink)
                                    .labelStyle(.titleAndIcon)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(ChatTheme.raised, in: Capsule())
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                            .allowsHitTesting(false)
                                    }
                                    .fixedSize(horizontal: true, vertical: false)
                                    .accessibilityIdentifier("environment-sender-\(id)")
                            }
                        }

                        HStack(spacing: 6) {
                            ConnectionStatusDot(status: status, size: 7)
                            Text(status.statusLabel)
                                .font(.caption)
                                .foregroundStyle(statusColor(for: status))
                                .lineLimit(1)

                            if let host = hostSummary(for: profile.address) {
                                Text("·")
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                                    .accessibilityHidden(true)
                                Text(host)
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("Open Main Chat", systemImage: "bubble.left") {
                    workspace.openMainChat(id)
                }
                if workspace.canOpenTerminal(for: id) {
                    Button("Open terminal", systemImage: "terminal") {
                        workspace.openTerminal(for: id)
                    }
                    .accessibilityIdentifier("environment-open-terminal-\(id)")
                }
                Button("Reconnect", systemImage: "arrow.clockwise") {
                    workspace.reconnectWorkspace(id)
                }
                Button(isPinned ? "Unpin environment" : "Pin environment", systemImage: isPinned ? "pin.slash" : "pin") {
                    workspace.toggleFavorite(id)
                }
                Button("Copy workspace ID", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = id
                }
                Divider()
                Button("Forget remote", systemImage: "trash", role: .destructive) {
                    forgetting = profile
                }
            } label: {
                RiptideIcon(glyph: .ellipsis, size: 17, weight: 1.6)
                    .foregroundStyle(ChatTheme.muted)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Actions for \(profile.name)")
        }
        .padding(.vertical, 2)
        .listRowBackground(ChatTheme.surface)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Forget", role: .destructive) {
                forgetting = profile
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button("Reconnect", systemImage: "arrow.clockwise") {
                workspace.reconnectWorkspace(id)
            }
            .tint(ChatTheme.sidebarAccent)
        }
        .accessibilityIdentifier("environment-row-\(id)")
    }

    private func statusColor(for status: HeaderConnectionStatus) -> Color {
        switch status {
        case .connected:
            ChatTheme.muted
        case .connecting, .reconnecting:
            ChatTheme.attention
        case .offline:
            ChatTheme.warning
        }
    }

    private func hostSummary(for address: String) -> String? {
        guard let url = URL(string: address), let host = url.host, !host.isEmpty else { return nil }
        if let user = url.user, !user.isEmpty {
            return "\(user)@\(host)"
        }
        return host
    }
}

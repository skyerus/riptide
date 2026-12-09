import RiptideCore
import SwiftUI

struct SettingsScreen: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var pairing = false
    @State private var confirmingClearCache = false
    @State private var cachedThreads = 0
    @State private var cacheBytes: Int64 = 0

    private var pairedProfiles: [RemoteProfile] {
        workspace.orderedProfiles.filter { $0.kind != .retiredCodex }
    }

    private var formattedCacheSize: String {
        ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        List {
            environmentsSection
            notificationsSection
            messagingSection
            clientStorageSection
            #if DEBUG
            if !workspace.roster.isEmpty && !pairedProfiles.isEmpty {
                workspaceSection
            }
            #endif
            aboutSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .accessibilityIdentifier("settings-screen")
        .onAppear {
            refreshStorageStats()
        }
        .sheet(isPresented: $pairing, onDismiss: {
            workspace.warmAllWorkspaces()
            refreshStorageStats()
        }) {
            PairRemoteScreen(store: workspace.remotes)
        }
        .alert("Clear local cache?", isPresented: $confirmingClearCache) {
            Button("Cancel", role: .cancel) {}
            Button("Clear cache", role: .destructive) {
                workspace.clearLocalCaches()
                refreshStorageStats()
            }
        } message: {
            Text("This removes cached thread lists and offline transcript snapshots from this device. Saved connections, credentials, and host chat history stay untouched.")
        }
    }

    private var environmentsSection: some View {
        let count = pairedProfiles.count
        let status = workspace.connectionStatus

        return Section {
            NavigationLink {
                EnvironmentsScreen()
                    .environment(workspace)
            } label: {
                HStack(spacing: 12) {
                    Label {
                        Text("Environments")
                            .foregroundStyle(ChatTheme.ink)
                    } icon: {
                        Image(systemName: "server.rack")
                            .foregroundStyle(ChatTheme.ink)
                    }
                    Spacer(minLength: 8)
                    if count > 0 {
                        connectionStatusPill(count: count, status: status)
                    } else {
                        Text("None")
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
            }
            .accessibilityIdentifier("settings-environments")
            .listRowBackground(ChatTheme.surface)

            Button {
                pairing = true
            } label: {
                Label {
                    Text("Pair remote")
                        .foregroundStyle(ChatTheme.ink)
                } icon: {
                    Image(systemName: "plus")
                        .foregroundStyle(ChatTheme.ink)
                }
            }
            .accessibilityIdentifier("settings-pair-remote")
            .listRowBackground(ChatTheme.surface)

            if count > 0 {
                Button {
                    workspace.reconnectAllWorkspaces()
                } label: {
                    Label {
                        Text("Reconnect all")
                            .foregroundStyle(ChatTheme.ink)
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(ChatTheme.ink)
                    }
                }
                .accessibilityIdentifier("settings-reconnect-all")
                .listRowBackground(ChatTheme.surface)
            }
        } header: {
            Text("Environments")
        }
    }

    private var notificationsSection: some View {
        Section("Notifications") {
            Button {
                workspace.showingAlerts = true
            } label: {
                HStack(spacing: 12) {
                    Label {
                        Text("Notifications")
                            .foregroundStyle(ChatTheme.ink)
                    } icon: {
                        Image(systemName: "bell.badge")
                            .foregroundStyle(ChatTheme.ink)
                    }
                    Spacer(minLength: 8)
                    Text(workspace.alerts.policy.delivery.title)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted.opacity(0.65))
                        .accessibilityHidden(true)
                }
            }
            .accessibilityIdentifier("settings-notifications")
            .listRowBackground(ChatTheme.surface)
        }
    }

    private var messagingSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { workspace.alwaysSteer },
                    set: { workspace.setAlwaysSteer($0) }
                )
            ) {
                Label {
                    Text("Always steer")
                        .foregroundStyle(ChatTheme.ink)
                } icon: {
                    Image(systemName: "arrow.up.circle")
                        .foregroundStyle(ChatTheme.ink)
                }
            }
            .tint(nil)
            .accessibilityIdentifier("settings-always-steer")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Messaging")
        } footer: {
            Text("Turn off message queuing and always steer active replies instead.")
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private var clientStorageSection: some View {
        Section {
            HStack {
                Label {
                    Text("Cached threads")
                        .foregroundStyle(ChatTheme.ink)
                } icon: {
                    Image(systemName: "tray.full")
                        .foregroundStyle(ChatTheme.ink)
                }
                Spacer(minLength: 8)
                Text(cachedThreads.formatted())
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.muted)
            }
            .accessibilityIdentifier("settings-cached-threads")
            .listRowBackground(ChatTheme.surface)

            HStack {
                Label {
                    Text("Local cache")
                        .foregroundStyle(ChatTheme.ink)
                } icon: {
                    Image(systemName: "internaldrive")
                        .foregroundStyle(ChatTheme.ink)
                }
                Spacer(minLength: 8)
                Text(formattedCacheSize)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.muted)
            }
            .accessibilityIdentifier("settings-cache-size")
            .listRowBackground(ChatTheme.surface)

            Button(role: .destructive) {
                confirmingClearCache = true
            } label: {
                Label("Clear local cache", systemImage: "trash")
                    .foregroundStyle(cacheBytes > 0 || cachedThreads > 0 ? ChatTheme.warning : ChatTheme.muted)
            }
            .disabled(cacheBytes == 0 && cachedThreads == 0)
            .accessibilityIdentifier("settings-clear-cache")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Client Storage")
        } footer: {
            Text("Clearing local cache removes offline thread snapshots from this device. Credentials and host history stay untouched.")
                .foregroundStyle(ChatTheme.muted)
        }
    }

    #if DEBUG
    private var workspaceSection: some View {
        Section("Workspace") {
            Toggle(
                "Show demo agents",
                isOn: Binding(
                    get: { workspace.showDemoAgents },
                    set: { workspace.setShowDemoAgents($0) }
                )
            )
            .tint(nil)
            .accessibilityIdentifier("settings-show-demo-agents")
            .listRowBackground(ChatTheme.surface)
        }
    }
    #endif

    private var aboutSection: some View {
        Section {
            HStack {
                Label {
                    Text("Version")
                        .foregroundStyle(ChatTheme.ink)
                } icon: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(ChatTheme.ink)
                }
                Spacer(minLength: 8)
                Text(appVersion)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.muted)
            }
            .accessibilityIdentifier("settings-version")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("About")
        } footer: {
            Text("Riptide · Private mobile client for ACP agents.")
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private func connectionStatusPill(count: Int, status: HeaderConnectionStatus) -> some View {
        HStack(spacing: 6) {
            ConnectionStatusDot(status: status, size: 7)
            Text(status.isConnected ? "\(count) paired" : status.statusLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(statusPillColor(for: status))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(ChatTheme.raised, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func statusPillColor(for status: HeaderConnectionStatus) -> Color {
        switch status {
        case .connected:
            ChatTheme.ink
        case .connecting, .reconnecting:
            ChatTheme.attention
        case .offline:
            ChatTheme.warning
        }
    }

    private func refreshStorageStats() {
        cachedThreads = workspace.cachedThreadCount()
        cacheBytes = workspace.totalLocalCacheBytes()
    }
}

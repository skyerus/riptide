import RiptideCore
import SwiftUI

struct RecoverConnectionsSheet: View {
    let store: RemoteStore
    var onRestored: ((Int) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var endpoint: String
    @State private var discovered: [DiscoveredRemoteConnection]?
    @State private var selectedIDs: Set<UUID> = []
    @State private var failure: String?
    @State private var searching: Task<Void, Never>?

    init(store: RemoteStore, onRestored: ((Int) -> Void)? = nil) {
        self.store = store
        self.onRestored = onRestored
        _endpoint = State(initialValue: store.suggestedRecoveryEndpoint)
    }

    private var restorableItems: [DiscoveredRemoteConnection] {
        (discovered ?? []).filter { !$0.alreadyConnected }
    }

    private var selectedItems: [DiscoveredRemoteConnection] {
        restorableItems.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            Form {
                hostSection
                if let failure {
                    Section {
                        Text(failure)
                            .foregroundStyle(ChatTheme.warning)
                            .accessibilityIdentifier("recover-error")
                    }
                }
                if let discovered {
                    resultsSection(discovered)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .moonpoolList()
            .navigationTitle("Recover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        searching?.cancel()
                        dismiss()
                    }
                }
                if discovered != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(selectedItems.count > 1 ? "Restore \(selectedItems.count)" : "Restore") {
                            restoreSelected()
                        }
                        .disabled(selectedItems.isEmpty || searching != nil)
                        .accessibilityIdentifier("recover-restore")
                    }
                }
            }
            .onDisappear { searching?.cancel() }
        }
    }

    private var hostSection: some View {
        let count = store.recoverableKeyCount
        return Section {
            TextField("wss://host.example/mux", text: $endpoint)
                .keyboardType(.URL)
                .submitLabel(.search)
                .onSubmit { findConnections() }
                .disabled(searching != nil)
                .accessibilityIdentifier("recover-endpoint")

            Button {
                findConnections()
            } label: {
                HStack(spacing: 10) {
                    if searching != nil {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "key.horizontal")
                            .foregroundStyle(ChatTheme.sidebarAccent)
                    }
                    Text(searching == nil ? "Find connections" : "Checking host…")
                        .foregroundStyle(ChatTheme.ink)
                }
            }
            .disabled(searching != nil || endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("recover-find")
        } header: {
            Text("Riptide host")
        } footer: {
            Text("Checks \(count) device \(count == 1 ? "key" : "keys") in Keychain against this host.")
        }
    }

    @ViewBuilder
    private func resultsSection(_ items: [DiscoveredRemoteConnection]) -> some View {
        if items.isEmpty {
            Section("Found connections") {
                Text("No authorized connections matched your saved device keys on this host.")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityIdentifier("recover-empty")
            }
        } else {
            Section {
                ForEach(items) { item in
                    discoveredRow(item)
                }
            } header: {
                Text("Found connections")
            } footer: {
                if restorableItems.isEmpty {
                    Text("All matching connections are already paired on this device.")
                } else {
                    Text("Selected connections will be saved in Keychain so they persist across reinstalls.")
                }
            }
        }
    }

    private func discoveredRow(_ item: DiscoveredRemoteConnection) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        return Button {
            guard !item.alreadyConnected else { return }
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.alreadyConnected ? "checkmark.circle.fill" : (isSelected ? "checkmark.circle.fill" : "circle"))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(item.alreadyConnected ? ChatTheme.muted : (isSelected ? ChatTheme.sidebarAccent : ChatTheme.muted))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.profile.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(1)

                        Text(item.profile.kind.name)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(ChatTheme.raised, in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)

                        if let sender = item.profile.senderName {
                            Text(sender)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)
                        }
                    }

                    Text(item.alreadyConnected ? "Already added" : item.profile.workspace)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.alreadyConnected)
        .accessibilityIdentifier("recover-row-\(item.profile.name)")
    }

    private func findConnections() {
        guard searching == nil else { return }
        failure = nil
        let target = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        searching = Task {
            defer { searching = nil }
            do {
                let items = try await store.discoverRecoverableConnections(endpoint: target)
                discovered = items
                selectedIDs = Set(items.filter { !$0.alreadyConnected }.map(\.id))
            } catch {
                if !Task.isCancelled {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private func restoreSelected() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        do {
            let added = try store.restoreDiscoveredConnections(items)
            onRestored?(added)
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}

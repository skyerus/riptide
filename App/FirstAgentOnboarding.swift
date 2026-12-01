import RiptideCore
import SwiftUI

struct FirstAgentOnboarding: View {
    let remotes: RemoteStore
    let codexConnected: () -> Void
    @State private var selection: RemoteKind?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "link")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .frame(width: 48, height: 48)
                        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityHidden(true)
                        .padding(.bottom, 10)
                    Text("Connect your first agent")
                        .font(.largeTitle.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Choose an agent you already run. Once it’s connected, its chats and Inbox will be here.")
                        .font(.body)
                        .foregroundStyle(ChatTheme.muted)
                }
                VStack(spacing: 4) {
                    ForEach(RemoteKind.allCases) { connectorRow($0) }
                }
                Link(destination: URL(string: "https://github.com/skyerus/riptide#pair-private-remotes")!) {
                    Label("Host setup guide", systemImage: "arrow.up.right")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                        .frame(minHeight: 44)
                }
            }
            .foregroundStyle(ChatTheme.ink)
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.horizontal, ChatTheme.gutter + 4)
            .padding(.vertical, 36)
            .frame(maxWidth: .infinity)
        }
        .background(ChatTheme.background.ignoresSafeArea())
        .sheet(item: $selection) { kind in
            PairRemoteScreen(store: remotes, initialKind: kind, codexConnected: codexConnected)
        }
    }

    private func connectorRow(_ kind: RemoteKind) -> some View {
        Button {
            selection = kind
        } label: {
            HStack(spacing: 14) {
                Image(systemName: kind.connectorSymbol)
                    .font(.title3)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(kind.name).font(.headline)
                    Text(kind.connectionDescription)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 42)
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.name)
        .accessibilityHint(kind.connectionDescription)
        .accessibilityIdentifier("connect-\(kind.rawValue)")
    }
}

extension RemoteKind {
    var connectorSymbol: String {
        switch self {
        case .hermes: "waveform"
        case .openClaw: "terminal"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .devinCLI: "laptopcomputer"
        case .grokBuild: "hammer"
        case .acp: "link"
        }
    }

    var connectionDescription: String {
        switch self {
        case .hermes, .openClaw: "SSH or private ACP endpoint"
        case .codex: "Private Codex App Server"
        case .devinCLI, .grokBuild: "ACP on your host"
        case .acp: "Connect any compatible ACP v1 runtime"
        }
    }
}

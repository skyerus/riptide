import RiptideCore
import SwiftUI

struct FirstAgentOnboarding: View {
    let remotes: RemoteStore
    @State private var selection: RemoteKind?
    @State private var recovering = false

    var body: some View {
        ScrollView {
            MoonpoolScene(layout: .preview, visible: selection == nil && !recovering)
                .frame(height: 274)
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Connect your first agent")
                        .font(.system(size: 32, weight: .medium))
                        .tracking(-0.6)
                        .lineSpacing(2)
                        .accessibilityAddTraits(.isHeader)
                    Text("Choose an agent you already run. Once paired, its threads and inbox live here.")
                        .font(.subheadline)
                        .lineSpacing(3)
                        .foregroundStyle(ChatTheme.muted)
                }

                if remotes.recoverableKeyCount > 0 {
                    recoverCard
                }

                VStack(spacing: 0) {
                    let kinds = RemoteKind.allCases
                    ForEach(Array(kinds.enumerated()), id: \.element.id) { index, kind in
                        connectorRow(kind)
                        if index < kinds.count - 1 {
                            Rectangle()
                                .fill(ChatTheme.sidebarDivider)
                                .frame(height: 0.5)
                                .padding(.leading, 52)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }

                Link(destination: URL(string: "https://github.com/skyerus/riptide#pair-private-remotes")!) {
                    HStack(spacing: 7) {
                        Text("Host setup guide")
                            .font(.subheadline.weight(.medium))
                        RiptideIcon(glyph: .arrowUpRight, size: 14, weight: 1.6)
                    }
                    .foregroundStyle(ChatTheme.muted)
                    .frame(minHeight: 44)
                }
            }
            .foregroundStyle(ChatTheme.ink)
            .frame(maxWidth: 440, alignment: .leading)
            .padding(.horizontal, ChatTheme.gutter + 4)
            .padding(.top, 4)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .background(ChatTheme.background.ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .sheet(item: $selection) { kind in
            PairRemoteScreen(store: remotes, initialKind: kind)
        }
        .sheet(isPresented: $recovering) {
            RecoverConnectionsSheet(store: remotes)
        }
    }

    private var recoverCard: some View {
        let count = remotes.recoverableKeyCount
        return Button {
            recovering = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Recover saved connections")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                    Text("\(count) device \(count == 1 ? "key" : "keys") in Keychain")
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted)
                }
                Spacer(minLength: 8)
                RiptideIcon(glyph: .chevronRight, size: 14, weight: 1.5)
                    .foregroundStyle(ChatTheme.muted.opacity(0.75))
            }
            .frame(minHeight: 52)
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
            .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(ChatTheme.sidebarAccent.opacity(0.35), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("onboarding-recover-connections")
    }

    private func connectorRow(_ kind: RemoteKind) -> some View {
        Button {
            selection = kind
        } label: {
            HStack(spacing: 14) {
                RiptideIcon(glyph: kind.connectorGlyph, size: 19, weight: 1.5)
                    .foregroundStyle(ChatTheme.ink.opacity(0.86))
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                    Text(kind.connectionDescription)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted)
                }
                Spacer(minLength: 8)
                RiptideIcon(glyph: .chevronRight, size: 14, weight: 1.5)
                    .foregroundStyle(ChatTheme.muted.opacity(0.75))
            }
            .frame(minHeight: 48)
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.name)
        .accessibilityHint(kind.connectionDescription)
        .accessibilityIdentifier("connect-\(kind.rawValue)")
    }
}

extension RemoteKind {
    var connectorGlyph: RiptideGlyph {
        switch self {
        case .hermes: .waveform
        case .openClaw: .terminal
        case .retiredCodex: .terminal
        case .devinCLI: .host
        case .grokBuild: .wrench
        case .acp: .link
        }
    }

    var connectorSymbol: String {
        switch self {
        case .hermes: "waveform"
        case .openClaw: "terminal"
        case .retiredCodex: "chevron.left.forwardslash.chevron.right"
        case .devinCLI: "laptopcomputer"
        case .grokBuild: "hammer"
        case .acp: "link"
        }
    }

    var connectionDescription: String {
        switch self {
        case .hermes, .openClaw: "Multiplexed WSS or private ACP endpoint"
        case .retiredCodex: "Unavailable"
        case .devinCLI, .grokBuild: "ACP on your host"
        case .acp: "Connect any compatible ACP v1 runtime"
        }
    }
}

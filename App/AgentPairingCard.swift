import RiptideCore
import SwiftUI

struct AgentPairingCard: View {
    let name: String
    let connecting: Bool
    let isDisabled: Bool
    let error: String?
    let connect: () -> Void
    let skip: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(ChatTheme.attention)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("Add to Agents")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                }

                Text(name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("agent-pairing-title")

            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("agent-pairing-error")
            }

            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                skipButton
                connectButton
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-pairing-card")
        .disabled(isDisabled)
    }

    private var skipButton: some View {
        Button(action: skip) {
            Text("Skip")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChatTheme.ink)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(ChatTheme.raised, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("skip-agent-pairing")
    }

    private var connectButton: some View {
        Button(action: connect) {
            HStack(spacing: 7) {
                if connecting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChatTheme.background)
                        .accessibilityHidden(true)
                }
                Text(connecting ? "Connecting…" : error == nil ? "Connect" : "Try again")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(ChatTheme.background)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
            .background(
                isDisabled ? ChatTheme.sidebarAccent.opacity(0.45) : ChatTheme.sidebarAccent,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(connecting ? "Connecting…" : error == nil ? "Connect agent" : "Try again")
        .accessibilityIdentifier("connect-hermes-agent")
    }
}

struct AgentPairingReceipt: View {
    let name: String
    let connected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: connected ? "checkmark.circle.fill" : "minus.circle")
                .font(.body)
                .foregroundStyle(connected ? ChatTheme.sidebarAccent : ChatTheme.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                Text(connected ? "Connected" : "Skipped")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(connected ? "connected-agent-receipt" : "skipped-agent-receipt")
    }
}

#if DEBUG
enum AgentPairingFixture {
    static var isEnabled: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["RIPTIDE_PAIRING_FIXTURE"] == "1" && environment["RIPTIDE_FIXTURE_NAMESPACE"] != nil
    }

    static func connect(_ invitation: HermesPairingInvitation, retrying: Bool) async throws -> String {
        try await Task.sleep(for: .seconds(3))
        if !retrying { throw Unavailable() }
        return invitation.displayName
    }

    private struct Unavailable: LocalizedError {
        var errorDescription: String? { "Couldn’t reach this agent." }
    }
}
#endif

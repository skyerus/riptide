import SwiftUI

struct ThreadHeaderBar: View {
    let title: String
    let agentName: String
    var agent: WorkspaceAgent? = nil
    var working = false
    var connectionStatus: HeaderConnectionStatus = .connected
    var modelBadge: String? = nil
    var statusLabel: String? = nil
    var onTap: (() -> Void)? = nil

    private var trimmedModelBadge: String? {
        guard let trimmed = modelBadge?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private var trimmedStatusLabel: String? {
        guard let trimmed = statusLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private var isMainChatTitle: Bool {
        title.caseInsensitiveCompare("Main Chat") == .orderedSame
    }

    private var displayTitle: String {
        isMainChatTitle ? agentName : title
    }

    private var secondaryLine: (text: String, showsDot: Bool)? {
        if let status = trimmedStatusLabel {
            return (status, true)
        }
        if !connectionStatus.isConnected {
            return (connectionStatus.statusLabel, true)
        }
        if !isMainChatTitle && title.caseInsensitiveCompare(agentName) != .orderedSame {
            return (agentName, false)
        }
        return nil
    }

    private var accessibilityDescription: String {
        if let status = trimmedStatusLabel {
            return "\(agentName), \(status)"
        }
        var parts = [agentName]
        if let badge = trimmedModelBadge {
            parts.append(badge)
        }
        parts.append(connectionStatus.statusLabel)
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let content = HStack(spacing: 8) {
            if let agent { AgentAvatar(agent: agent, size: 29, working: working) }
            VStack(alignment: .leading, spacing: 1.5) {
                Text(displayTitle)
                    .font(.headline.weight(.semibold))
                    .tracking(-0.2)
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let secondary = secondaryLine {
                    HStack(spacing: 5) {
                        if secondary.showsDot {
                            ConnectionStatusDot(status: connectionStatus, size: 6)
                                .accessibilityHidden(true)
                        }
                        Text(secondary.text)
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())

        if let onTap {
            Button(action: onTap) {
                content
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(accessibilityDescription)
            .accessibilityAddTraits([.isHeader, .isButton])
            .accessibilityIdentifier("thread-header-bar")
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue(accessibilityDescription)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("thread-header-bar")
        }
    }
}

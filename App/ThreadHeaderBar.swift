import SwiftUI

struct ThreadHeaderBar: View {
    let title: String
    let agentName: String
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
        let content = VStack(alignment: .center, spacing: 1) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .tracking(-0.2)
                .foregroundStyle(ChatTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 5) {
                ConnectionStatusDot(status: connectionStatus)
                    .accessibilityHidden(true)

                if let status = trimmedStatusLabel {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(agentName)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                        .layoutPriority(1)

                    if let badge = trimmedModelBadge {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted.opacity(0.7))
                            .accessibilityHidden(true)
                        Text(badge)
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

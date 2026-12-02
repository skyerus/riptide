import RiptideCore
import SwiftUI

struct ChatUsageRoute {
    let executorName: String
    let activeModelID: String?
    let cachedSnapshot: SubscriptionUsageSnapshot?
    let load: () async throws -> SubscriptionUsageSnapshot

    var primaryRemainingSummary: String? {
        guard let window = cachedSnapshot?.primaryConstraint(forModel: activeModelID) else { return nil }
        return "\(Int(window.remainingPercent.rounded()))% left"
    }
}

struct SubscriptionUsageSheet: View {
    let route: ChatUsageRoute
    let context: ContextUsage?
    let contextIsLastReported: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SubscriptionUsageSnapshot?
    @State private var loading = false
    @State private var loadError: String?

    init(route: ChatUsageRoute, context: ContextUsage?, contextIsLastReported: Bool = false) {
        self.route = route
        self.context = context
        self.contextIsLastReported = contextIsLastReported
        _snapshot = State(initialValue: route.cachedSnapshot)
    }

    private var title: String {
        let name = snapshot?.providerName ?? route.executorName
        return "\(name) Usage"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    subscriptionSection
                    contextSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                    .accessibilityLabel("Refresh usage")
                    .accessibilityIdentifier("usage-refresh")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("usage-done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.regularMaterial)
        .task {
            await refresh()
        }
    }

    @ViewBuilder
    private var subscriptionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("SUBSCRIPTION")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChatTheme.muted)
                    .tracking(0.4)
                if let plan = snapshot?.planLabel {
                    Text(plan)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(ChatTheme.raised, in: Capsule())
                        .overlay { Capsule().strokeBorder(ChatTheme.border, lineWidth: 0.5) }
                        .accessibilityIdentifier("usage-plan-label")
                }
                Spacer(minLength: 4)
                if loading && snapshot != nil {
                    ProgressView()
                        .controlSize(.mini)
                } else if let checkedAt = snapshot?.checkedAt {
                    TimelineView(.periodic(from: .now, by: 30)) { timeline in
                        Text(Self.updatedLabel(checkedAt, now: timeline.date))
                            .font(.caption2)
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
            }

            if let snapshot, snapshot.isAvailable {
                windowsContent(snapshot)
            } else if loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking \(route.executorName) usage…")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(ChatTheme.border, lineWidth: 0.5) }
                .accessibilityIdentifier("usage-loading")
            } else {
                unavailableCard
            }
        }
    }

    @ViewBuilder
    private func windowsContent(_ snapshot: SubscriptionUsageSnapshot) -> some View {
        let ordered = snapshot.orderedWindows(forModel: route.activeModelID)
        let groups = groupedWindows(ordered)
        if groups.count > 1 || groups.first?.title != nil {
            VStack(spacing: 10) {
                ForEach(groups) { group in
                    UsageGroupCard(group: group, activeModelID: route.activeModelID)
                }
            }
        } else {
            VStack(spacing: 10) {
                ForEach(ordered) { window in
                    UsageWindowCard(window: window,
                                    isActiveModel: window.applies(toModel: route.activeModelID))
                }
            }
        }
    }

    private var unavailableCard: some View {
        let unsupported = snapshot?.unavailableReason == .unsupported
        let message = loadError
            ?? snapshot?.unavailableMessage
            ?? (unsupported
                ? "\(route.executorName) does not report subscription usage."
                : "Could not read \(route.executorName) subscription usage.")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: unsupported ? "gauge.with.dots.needle.0percent" : "exclamationmark.triangle")
                    .font(.body)
                    .foregroundStyle(unsupported ? ChatTheme.muted : ChatTheme.attention)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityIdentifier("usage-unavailable")
            }
            if !unsupported {
                Button("Try Again") {
                    Task { await refresh() }
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.bordered)
                .accessibilityIdentifier("usage-retry")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(ChatTheme.border, lineWidth: 0.5) }
    }

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("THIS CHAT · CONTEXT WINDOW")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.muted)
                .tracking(0.4)

            VStack(alignment: .leading, spacing: 8) {
                if let context {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(context.used.formatted()) of \(context.capacity.formatted()) tokens")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(ChatTheme.ink)
                            .accessibilityIdentifier("usage-context-tokens")
                        Spacer(minLength: 8)
                        Text("\(Int((context.fraction * 100).rounded()))% used")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(ChatTheme.muted)
                    }
                    UsageProgressBar(fraction: context.fraction, tint: ChatTheme.sidebarAccent, height: 6)
                    if contextIsLastReported {
                        Text("Last reported by the agent")
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                    }
                } else {
                    Text("Token usage is unavailable for this chat.")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(ChatTheme.border, lineWidth: 0.5) }
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            snapshot = try await route.load()
        } catch {
            if !Task.isCancelled {
                loadError = error.localizedDescription
            }
        }
    }

    private func groupedWindows(_ windows: [SubscriptionUsageSnapshot.Window]) -> [UsageWindowGroup] {
        var order: [String] = []
        var map: [String: (title: String?, windows: [SubscriptionUsageSnapshot.Window])] = [:]
        for window in windows {
            let key = window.group ?? "__ungrouped__"
            if map[key] == nil {
                order.append(key)
                map[key] = (window.group, [])
            }
            map[key]?.windows.append(window)
        }
        return order.compactMap { key -> UsageWindowGroup? in
            guard let entry = map[key] else { return nil }
            let sorted = entry.windows.enumerated().sorted { lhs, rhs in
                if lhs.element.kind.sortOrder != rhs.element.kind.sortOrder {
                    return lhs.element.kind.sortOrder < rhs.element.kind.sortOrder
                }
                return lhs.offset < rhs.offset
            }.map(\.element)
            return UsageWindowGroup(id: key, title: entry.title, windows: sorted)
        }
    }

    private static func updatedLabel(_ date: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(date))
        if elapsed < 45 { return "Updated just now" }
        let minutes = Int(elapsed / 60)
        if minutes < 60 { return "Updated \(minutes)m ago" }
        return "Updated \(date.formatted(date: .omitted, time: .shortened))"
    }
}

private struct UsageWindowGroup: Identifiable {
    let id: String
    let title: String?
    let windows: [SubscriptionUsageSnapshot.Window]
}

private struct UsageGroupCard: View {
    let group: UsageWindowGroup
    let activeModelID: String?

    private var matchesActiveModel: Bool {
        group.windows.contains { $0.applies(toModel: activeModelID) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = group.title {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                    if matchesActiveModel {
                        Text("Current model")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ChatTheme.sidebarAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                            .accessibilityIdentifier("usage-current-model-badge")
                    }
                    Spacer(minLength: 4)
                }
            }
            ForEach(Array(group.windows.enumerated()), id: \.element.id) { index, window in
                if index > 0 {
                    Divider().overlay(ChatTheme.border.opacity(0.7))
                }
                UsageWindowRow(window: window, compactTitle: group.title != nil)
            }
        }
        .padding(14)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(matchesActiveModel ? ChatTheme.sidebarAccent.opacity(0.42) : ChatTheme.border,
                              lineWidth: matchesActiveModel ? 1 : 0.5)
        }
    }
}

private struct UsageWindowCard: View {
    let window: SubscriptionUsageSnapshot.Window
    let isActiveModel: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isActiveModel {
                Text("Current model")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                    .accessibilityIdentifier("usage-current-model-badge")
            }
            UsageWindowRow(window: window, compactTitle: false)
        }
        .padding(14)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(isActiveModel ? ChatTheme.sidebarAccent.opacity(0.42) : ChatTheme.border,
                              lineWidth: isActiveModel ? 1 : 0.5)
        }
    }
}

private struct UsageWindowRow: View {
    let window: SubscriptionUsageSnapshot.Window
    let compactTitle: Bool

    private var remainingInt: Int {
        Int(window.remainingPercent.rounded())
    }

    private var tint: Color {
        if window.remainingPercent <= 10 { return ChatTheme.warning }
        if window.remainingPercent <= 25 { return ChatTheme.attention }
        return ChatTheme.sidebarAccent
    }

    private var heading: String {
        if compactTitle {
            if let duration = Self.durationLabel(window.windowDurationMinutes) {
                return "\(window.kind.defaultLabel) · \(duration)"
            }
            return window.kind.defaultLabel
        }
        if let duration = Self.durationLabel(window.windowDurationMinutes),
           !window.label.localizedCaseInsensitiveContains(duration) {
            return "\(window.label) · \(duration)"
        }
        return window.label
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            let reset = window.resetsAt.flatMap { Self.resetLabel($0, now: timeline.date) }
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(heading)
                        .font(compactTitle ? .footnote.weight(.medium) : .subheadline.weight(.semibold))
                        .foregroundStyle(compactTitle ? ChatTheme.muted : ChatTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(remainingInt)%")
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .foregroundStyle(ChatTheme.ink)
                        Text("left")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
                UsageProgressBar(fraction: window.remainingFraction, tint: tint, height: 7)
                if let reset {
                    HStack {
                        Text(reset)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ChatTheme.muted)
                        Spacer(minLength: 8)
                        Text("\(Int(window.usedPercent.rounded()))% used")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ChatTheme.muted.opacity(0.85))
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(heading)
            .accessibilityValue([
                "\(remainingInt)% left",
                reset
            ].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("usage-window-\(window.id)")
        }
    }

    private static func durationLabel(_ minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        if minutes % 1_440 == 0 {
            let days = minutes / 1_440
            return days == 7 ? "7d" : "\(days)d"
        }
        if minutes % 60 == 0 {
            return "\(minutes / 60)h"
        }
        return "\(minutes)m"
    }

    private static func resetLabel(_ date: Date, now: Date) -> String {
        let remaining = date.timeIntervalSince(now)
        if remaining <= 0 { return "Resets now" }
        if remaining < 60 { return "Resets momentarily" }
        let totalMinutes = Int(remaining / 60)
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return hours > 0 ? "Resets in \(days)d \(hours)h" : "Resets in \(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "Resets in \(hours)h \(minutes)m" : "Resets in \(hours)h"
        }
        return "Resets in \(minutes)m"
    }
}

private struct UsageProgressBar: View {
    let fraction: Double
    let tint: Color
    var height: CGFloat = 7

    var body: some View {
        let clamped = max(0, min(1, fraction))
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.09))
                if clamped > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(height, geometry.size.width * clamped))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

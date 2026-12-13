import RiptideCore
import SwiftUI

/// Native iOS inline card rendered in chat transcripts when an agent creates, edits, pauses,
/// resumes, triggers, or removes a scheduled job (```job-card blocks or live host diffs).
struct ChatJobCardView: View {
    let card: JobCard
    var model: AgentChatModel? = nil
    var onOpenJobs: ((String?) -> Void)? = nil

    @State private var promptExpanded = false
    @State private var busyAction: AgentJobMutationAction?
    @State private var runFeedback = false
    @State private var mutationError: String?

    private var liveJob: AgentJob? {
        model?.jobs.first(where: { $0.id == card.jobID })
    }

    private var effectiveStatus: AgentJobStatus {
        if let liveJob {
            return liveJob.status
        }
        if let snapshot = model?.jobsSnapshot, snapshot.supported, card.action != .removed {
            // If we have loaded live jobs and this job is no longer there, reflect removal cleanly.
            if !snapshot.jobs.isEmpty {
                return .removed
            }
        }
        return card.status
    }

    private var effectiveSchedule: String {
        liveJob?.schedule.displayWithTimezone ?? card.scheduleWithTimezone
    }

    private var effectiveCron: String? {
        liveJob?.schedule.expr ?? card.cron
    }

    private var effectivePrompt: String? {
        liveJob?.prompt ?? card.prompt
    }

    private var effectiveDeliver: String? {
        liveJob?.deliver ?? card.deliver
    }

    private var effectiveNextRunDate: Date? {
        liveJob?.nextRunAt ?? card.nextRunDate
    }

    private var canMutateLive: Bool {
        guard let model, effectiveStatus != .removed else { return false }
        if let snapshot = model.jobsSnapshot {
            return snapshot.supported && snapshot.canMutate
        }
        return true
    }

    private var canRunNowLive: Bool {
        guard let model, effectiveStatus != .removed else { return false }
        return model.jobsSnapshot?.canRunNow ?? false
    }

    private var badgeTint: Color {
        switch card.action {
        case .created, .resumed, .triggered:
            ChatTheme.sidebarAccent
        case .updated:
            ChatTheme.attention
        case .paused:
            ChatTheme.muted
        case .removed:
            ChatTheme.warning
        }
    }

    private var borderColor: Color {
        switch card.action {
        case .created, .resumed:
            ChatTheme.sidebarAccent.opacity(0.32)
        case .updated:
            ChatTheme.attention.opacity(0.34)
        case .removed:
            ChatTheme.warning.opacity(0.32)
        case .paused, .triggered:
            ChatTheme.border
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            topStrip

            VStack(alignment: .leading, spacing: 4) {
                Text(liveJob?.name ?? card.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(effectiveSchedule)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(effectiveStatus == .paused || effectiveStatus == .removed ? ChatTheme.muted : ChatTheme.sidebarAccent)
                        .lineLimit(1)
                        .layoutPriority(1)

                    if let cron = effectiveCron, !cron.isEmpty, cron != effectiveSchedule {
                        Text(cron)
                            .font(.caption2.monospaced())
                            .foregroundStyle(ChatTheme.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ChatTheme.raised, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }

            if !card.changes.isEmpty {
                changesDiffSection
            }

            if let note = card.note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let prompt = effectivePrompt, !prompt.isEmpty {
                promptSection(prompt)
            }

            if hasMetaStrip {
                metaStrip
            }

            if let mutationError {
                Text(mutationError)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if canMutateLive || onOpenJobs != nil {
                footerControls
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(borderColor, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("job-card-\(card.jobID)-\(card.action.rawValue)")
    }

    private var topStrip: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(badgeTint)
                    .frame(width: 6, height: 6)
                Text(card.action.badgeLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(badgeTint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(badgeTint.opacity(0.14), in: Capsule())

            Spacer(minLength: 8)

            if liveStatusDiffers {
                Text(effectiveStatus == .paused ? "Now paused" : effectiveStatus == .removed ? "Removed" : "Active")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(effectiveStatus == .removed ? ChatTheme.warning : ChatTheme.muted)
            } else {
                RiptideIcon(glyph: .jobs, size: 14, weight: 1.5)
                    .foregroundStyle(ChatTheme.muted.opacity(0.85))
            }
        }
    }

    private var liveStatusDiffers: Bool {
        if card.action == .removed { return false }
        return effectiveStatus != card.status
    }

    private var changesDiffSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(card.changes.enumerated()), id: \.element.id) { index, change in
                if index > 0 {
                    Rectangle()
                        .fill(ChatTheme.sidebarDivider)
                        .frame(height: 0.5)
                        .padding(.vertical, 8)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(change.field)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(change.before)
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                            .strikethrough(true, color: ChatTheme.muted.opacity(0.75))
                            .lineLimit(2)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ChatTheme.attention)
                            .accessibilityHidden(true)
                        Text(change.after)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(2)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.raised.opacity(0.7), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ChatTheme.border.opacity(0.7), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func promptSection(_ prompt: String) -> some View {
        let isLong = prompt.count > 110 || prompt.contains("\n")
        return VStack(alignment: .leading, spacing: 4) {
            Text(prompt)
                .font(.footnote)
                .foregroundStyle(ChatTheme.ink.opacity(0.84))
                .lineLimit(promptExpanded ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            if isLong {
                Button(promptExpanded ? "Show less" : "Show full prompt") {
                    withAnimation(.snappy(duration: 0.2)) {
                        promptExpanded.toggle()
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
                .buttonStyle(.plain)
            }
        }
    }

    private var hasMetaStrip: Bool {
        effectiveNextRunDate != nil || card.nextRun != nil || effectiveDeliver != nil || !card.skills.isEmpty
    }

    private var metaStrip: some View {
        HStack(spacing: 10) {
            if effectiveStatus != .paused && effectiveStatus != .removed {
                if let date = effectiveNextRunDate {
                    Label(AgentJobFormatters.nextRunShort(date), systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                } else if let rawNext = card.nextRun {
                    Label(rawNext, systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                }
            }
            if let deliver = effectiveDeliver {
                Label(deliver, systemImage: "paperplane")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(1)
            }
            if let firstSkill = card.skills.first {
                let extra = card.skills.count > 1 ? " +\(card.skills.count - 1)" : ""
                Text("\(firstSkill)\(extra)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(ChatTheme.raised, in: Capsule())
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .labelStyle(CompactIconLabelStyle())
    }

    private var footerControls: some View {
        HStack(spacing: 8) {
            if canMutateLive {
                let isPaused = effectiveStatus == .paused
                let action: AgentJobMutationAction = isPaused ? .resume : .pause
                Button {
                    performMutation(action)
                } label: {
                    HStack(spacing: 5) {
                        if busyAction == action {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(isPaused ? "Resume" : "Pause")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(isPaused ? ChatTheme.sidebarAccent : ChatTheme.ink)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(ChatTheme.raised, in: Capsule())
                    .overlay { Capsule().strokeBorder(ChatTheme.border, lineWidth: 0.5) }
                }
                .buttonStyle(.plain)
                .disabled(busyAction != nil)
                .accessibilityIdentifier("job-card-toggle-\(card.jobID)")
            }

            if canRunNowLive && effectiveStatus != .paused {
                Button {
                    performMutation(.run)
                } label: {
                    HStack(spacing: 5) {
                        if busyAction == .run {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: runFeedback ? "checkmark" : "bolt.fill")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(runFeedback ? "Triggered" : "Run now")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(runFeedback ? ChatTheme.sidebarAccent : ChatTheme.ink)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(ChatTheme.raised, in: Capsule())
                    .overlay { Capsule().strokeBorder(ChatTheme.border, lineWidth: 0.5) }
                }
                .buttonStyle(.plain)
                .disabled(busyAction != nil)
                .accessibilityIdentifier("job-card-run-\(card.jobID)")
            }

            Spacer(minLength: 4)

            if let onOpenJobs {
                Button {
                    onOpenJobs(effectiveStatus == .removed ? nil : card.jobID)
                } label: {
                    HStack(spacing: 4) {
                        Text("All jobs")
                            .font(.caption.weight(.medium))
                        RiptideIcon(glyph: .chevronRight, size: 10, weight: 1.7)
                    }
                    .foregroundStyle(ChatTheme.muted)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("job-card-open-all-\(card.jobID)")
            }
        }
        .padding(.top, 2)
    }

    private func performMutation(_ action: AgentJobMutationAction) {
        guard let model, busyAction == nil else { return }
        busyAction = action
        mutationError = nil
        Task {
            defer { busyAction = nil }
            do {
                _ = try await model.mutateJob(card.jobID, action: action)
                if action == .run {
                    runFeedback = true
                    try? await Task.sleep(for: .seconds(2))
                    runFeedback = false
                }
            } catch {
                mutationError = error.localizedDescription
            }
        }
    }
}

private struct CompactIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
                .font(.system(size: 10, weight: .medium))
            configuration.title
        }
    }
}

enum AgentJobFormatters {
    static func nextRunShort(_ date: Date, now: Date = .now) -> String {
        let delta = date.timeIntervalSince(now)
        if delta <= 60 { return "Due now" }
        if delta < 3600 {
            let mins = max(1, Int((delta / 60).rounded()))
            return "in \(mins)m"
        }
        if delta < 86_400 {
            let hours = Int(delta / 3600)
            let mins = Int((delta.truncatingRemainder(dividingBy: 3600)) / 60)
            return mins >= 10 ? "in \(hours)h \(mins)m" : "in \(hours)h"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE HH:mm"
        return formatter.string(from: date)
    }

    static func relativePast(_ date: Date, now: Date = .now) -> String {
        let delta = max(0, now.timeIntervalSince(date))
        if delta < 60 { return "Just now" }
        if delta < 3600 { return "\(Int(delta / 60))m ago" }
        if delta < 86_400 { return "\(Int(delta / 3600))h ago" }
        let days = Int(delta / 86_400)
        return days == 1 ? "Yesterday" : "\(days)d ago"
    }

    static func absoluteDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

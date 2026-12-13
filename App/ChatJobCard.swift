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

    private var effectiveNextRunDate: Date? {
        if let job = liveJob, job.schedule.displayWithTimezone == card.scheduleWithTimezone { return job.nextRunAt }
        return card.nextRunDate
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

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                JobLight(color: badgeTint)
                Text(card.action.badgeLabel).font(.caption.weight(.semibold)).foregroundStyle(badgeTint)
                Spacer()
                if effectiveStatus != card.status {
                    Text("Now \(effectiveStatus.label.lowercased())").font(.caption).foregroundStyle(ChatTheme.muted)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(card.name)
                    .font(.headline).tracking(-0.4)
                    .foregroundStyle(ChatTheme.ink)
                if !card.changes.contains(where: \.isSchedule) {
                    Text(card.scheduleWithTimezone)
                        .font(.subheadline).foregroundStyle(ChatTheme.sidebarAccent)
                }
            }

            if !card.changes.isEmpty {
                changesDiffSection
            }

            if let note = card.note { Text(note).font(.footnote).foregroundStyle(ChatTheme.muted) }
            if let prompt = card.prompt, !prompt.isEmpty, !card.changes.contains(where: { $0.field.lowercased() == "prompt" }) {
                promptSection(prompt)
            }
            if effectiveStatus != .paused && effectiveStatus != .removed {
                if let date = effectiveNextRunDate {
                    Text(AgentJobFormatters.nextRunShort(date, timezone: liveJob?.schedule.timezone ?? card.timezone))
                        .font(.footnote).foregroundStyle(ChatTheme.muted)
                } else if let next = card.nextRun {
                    Text("Next \(next)").font(.footnote).foregroundStyle(ChatTheme.muted)
                }
            }
            if let mutationError { Text(mutationError).font(.footnote).foregroundStyle(ChatTheme.warning) }
            if canMutateLive || canRunNowLive || onOpenJobs != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) { controls }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { controls }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(ChatTheme.surface.opacity(0.94))
            shape.fill(RadialGradient(colors: [badgeTint.opacity(0.12), .clear], center: .topLeading,
                                      startRadius: 0, endRadius: 210))
            shape.strokeBorder(badgeTint.opacity(0.23), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("job-card-\(card.jobID)-\(card.action.rawValue)")
    }

    private var scheduleChangeLabel: String {
        guard let zone = card.timezone?.split(separator: "/").last else { return "Schedule" }
        return "Schedule · " + zone.replacingOccurrences(of: "_", with: " ")
    }

    private var changesDiffSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(card.changes) { change in
                VStack(alignment: .leading, spacing: 4) {
                    Text(change.isSchedule ? scheduleChangeLabel : change.field)
                        .font(.caption.weight(.medium)).foregroundStyle(ChatTheme.muted)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(change.beforeSummary).foregroundStyle(ChatTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.right").font(.caption)
                            .foregroundStyle(badgeTint).accessibilityLabel("changed to")
                        Text(change.afterSummary).foregroundStyle(ChatTheme.ink).fontWeight(.medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                }

            }
        }
        .padding(12)
        .background(ChatTheme.veil.opacity(0.36), in: RoundedRectangle(cornerRadius: 14))
    }


    private func promptSection(_ prompt: String) -> some View {
        let isLong = prompt.count > 110 || prompt.contains("\n")
        return VStack(alignment: .leading, spacing: 4) {
            if promptExpanded {
                ChatMarkdown(source: prompt)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.ink.opacity(0.84))
            } else {
                Text(prompt)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.ink.opacity(0.84))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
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

    @ViewBuilder private var controls: some View {
        if canMutateLive {
            let paused = effectiveStatus == .paused
            let action: AgentJobMutationAction = paused ? .resume : .pause
            JobPill(title: paused ? "Resume" : "Pause", symbol: paused ? "play" : "pause", busy: busyAction == action) {
                performMutation(action)
            }
            .disabled(busyAction != nil)
            .accessibilityIdentifier("job-card-toggle-\(card.jobID)")
        }
        if canRunNowLive && effectiveStatus != .paused {
            JobPill(title: runFeedback ? "Triggered" : "Run now", symbol: runFeedback ? "checkmark" : "play", busy: busyAction == .run) {
                performMutation(.run)
            }
            .disabled(busyAction != nil)
            .accessibilityIdentifier("job-card-run-\(card.jobID)")
        }
        if let onOpenJobs {
            JobPill(title: "All jobs", symbol: "clock") { onOpenJobs(effectiveStatus == .removed ? nil : card.jobID) }
                .accessibilityIdentifier("job-card-open-all-\(card.jobID)")
        }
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

struct JobLight: View {
    let color: Color

    var body: some View {
        Circle().fill(color).frame(width: 6, height: 6)
            .background { Circle().fill(color.opacity(0.2)).frame(width: 13, height: 13).blur(radius: 2) }
            .accessibilityHidden(true)
    }
}

struct JobPill: View {
    let title: String
    let symbol: String
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbol).font(.caption)
                }
                Text(title).font(.footnote.weight(.medium))
            }
            .foregroundStyle(ChatTheme.ink)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .chatGlass(in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

enum AgentJobFormatters {
    static func nextRunShort(_ date: Date, timezone: String? = nil, now: Date = .now) -> String {
        if date.timeIntervalSince(now) < 60 { return "Due now" }
        var calendar = Calendar.current
        calendar.timeZone = timezone.flatMap(TimeZone.init(identifier:)) ?? .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "h:mm a"
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "Next today at \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "Next tomorrow at \(time)"
        }
        formatter.dateFormat = "EEE, MMM d"
        return "Next \(formatter.string(from: date)) at \(time)"
    }


    static func absoluteDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Compact inline transcript event card rendered when a scheduled job fires and invokes the agent in chat.
struct ChatCronInvocationView: View {
    let invocation: CronInvocation
    var photos: [TranscriptPhoto] = []
    var model: AgentChatModel? = nil
    var photoClient: CodexLiveClient? = nil
    var timestamp: Date? = nil
    var onOpenJobs: ((String?) -> Void)? = nil

    @State private var outputExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var matchedJob: AgentJob? {
        guard let model else { return nil }
        return invocation.matchedJob(in: model.jobs)
    }

    private var targetJobID: String? {
        matchedJob?.id ?? invocation.jobID
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    JobLight(color: ChatTheme.sidebarAccent)
                    Text(invocation.badgeLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                    if let timestamp {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted.opacity(0.6))
                            .accessibilityHidden(true)
                        Text(timestamp, format: .dateTime.hour().minute())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ChatTheme.muted)
                    }
                    Spacer(minLength: 8)
                    if let onOpenJobs {
                        Button {
                            onOpenJobs(targetJobID ?? invocation.jobName)
                        } label: {
                            HStack(spacing: 3) {
                                Text("Job")
                                    .font(.caption.weight(.medium))
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(ChatTheme.muted)
                            .padding(.leading, 6)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(invocation.jobName)")
                        .accessibilityIdentifier("cron-invocation-open-job")
                    }
                }

                Text(invocation.jobName)
                    .font(.subheadline.weight(.semibold))
                    .tracking(-0.2)
                    .foregroundStyle(ChatTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cron-invocation-title")

                if let output = invocation.output {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            outputExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(outputExpanded ? "Hide output" : invocation.outputToggleLabel)
                                .font(.caption.weight(.medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(outputExpanded ? 90 : 0))
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(ChatTheme.muted)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(outputExpanded ? "Expanded" : "Collapsed")
                    .accessibilityHint(outputExpanded ? "Hides scheduled job output" : "Shows scheduled job output")
                    .accessibilityIdentifier("cron-invocation-toggle-output")

                    if outputExpanded {
                        VStack(alignment: .leading, spacing: 10) {
                            Rectangle()
                                .fill(ChatTheme.sidebarDivider)
                                .frame(height: 0.5)
                                .accessibilityHidden(true)
                            ChatMarkdown(source: output)
                                .font(.footnote)
                                .foregroundStyle(ChatTheme.ink.opacity(0.88))
                                .accessibilityIdentifier("cron-invocation-output")
                        }
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape.fill(ChatTheme.surface.opacity(0.84))
                shape.fill(RadialGradient(
                    colors: [ChatTheme.sidebarAccent.opacity(0.09), .clear],
                    center: .topLeading,
                    startRadius: 0,
                    endRadius: 180
                ))
                shape.strokeBorder(ChatTheme.sidebarAccent.opacity(0.18), lineWidth: 0.5)
            }

            if !photos.isEmpty {
                TranscriptPhotoStrip(photos: photos, photoClient: photoClient)
            }
        }
        .transcriptTimestamp(timestamp, outgoing: false, alignment: .center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cron-invocation-card")
    }
}

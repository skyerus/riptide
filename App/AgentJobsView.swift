import RiptideCore
import SwiftUI
import UIKit

/// Cross-agent scheduled jobs overview rendered in the Home `Jobs` tab.
struct WorkspaceJobsView: View {
    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case active = "Active"
        case paused = "Paused"
        var id: String { rawValue }
    }

    private struct SelectedJobTarget: Identifiable {
        let agent: WorkspaceAgent
        let model: AgentChatModel
        let jobID: String
        var id: String { "\(agent.id)::\(jobID)" }
    }

    @Environment(WorkspaceState.self) private var workspace
    @State private var filter: StatusFilter = .all
    @State private var refreshing = false
    @State private var selectedTarget: SelectedJobTarget?
    @State private var pendingDelete: (agent: WorkspaceAgent, model: AgentChatModel, job: AgentJob)?
    @State private var actionError: String?

    private var agentEntries: [(agent: WorkspaceAgent, model: AgentChatModel)] {
        workspace.rosterAgents().compactMap { agent in
            guard let model = workspace.agentChatModel(for: agent.id) else { return nil }
            return (agent, model)
        }
    }

    private var totalJobsCount: Int {
        agentEntries.reduce(0) { $0 + $1.model.jobs.count }
    }

    private var activeJobsCount: Int {
        agentEntries.reduce(0) { $0 + $1.model.jobs.count { !$0.isPaused } }
    }

    private var pausedJobsCount: Int {
        agentEntries.reduce(0) { $0 + $1.model.jobs.count { $0.isPaused } }
    }

    private func filteredJobs(for model: AgentChatModel) -> [AgentJob] {
        switch filter {
        case .all: model.jobs
        case .active: model.jobs.filter { !$0.isPaused }
        case .paused: model.jobs.filter { $0.isPaused }
        }
    }

    var body: some View {
        let entries = agentEntries
        let populated = entries.filter { !filteredJobs(for: $0.model).isEmpty }
        let anyLoading = refreshing || entries.contains { $0.model.loadingJobs && $0.model.jobsSnapshot == nil }

        List {
            if let actionError {
                Text(actionError)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .listRowBackground(ChatTheme.background)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 27, bottom: 4, trailing: 27))
            }

            if totalJobsCount > 0 && pausedJobsCount > 0 && activeJobsCount > 0 {
                filterRow
                    .listRowBackground(ChatTheme.background)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 27, bottom: 10, trailing: 27))
            }

            if populated.isEmpty {
                if anyLoading {
                    loadingState
                        .listRowBackground(ChatTheme.background)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 12, leading: 27, bottom: 12, trailing: 27))
                } else {
                    emptyState
                        .listRowBackground(ChatTheme.background)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 20, leading: 27, bottom: 20, trailing: 27))
                }
            } else {
                ForEach(populated, id: \.agent.id) { entry in
                    let jobs = filteredJobs(for: entry.model)
                    Section {
                        ForEach(jobs) { job in
                            JobSummaryRow(job: job) {
                                selectedTarget = SelectedJobTarget(agent: entry.agent, model: entry.model, jobID: job.id)
                            }
                            .listRowBackground(ChatTheme.background)
                            .listRowSeparatorTint(ChatTheme.sidebarDivider)
                            .listRowInsets(EdgeInsets(top: 0, leading: 27, bottom: 0, trailing: 27))
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if entry.model.jobsSnapshot?.canMutate != false {
                                    Button("Delete", role: .destructive) {
                                        pendingDelete = (entry.agent, entry.model, job)
                                    }
                                    Button {
                                        togglePause(job, on: entry.model)
                                    } label: {
                                        Label(job.isPaused ? "Resume" : "Pause",
                                              systemImage: job.isPaused ? "play.fill" : "pause.fill")
                                    }
                                    .tint(job.isPaused ? ChatTheme.sidebarAccent : ChatTheme.muted)
                                }
                            }
                        }
                    } header: {
                        agentSectionHeader(agent: entry.agent, activeCount: jobs.count { !$0.isPaused }, totalCount: jobs.count)
                            .textCase(nil)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .contentMargins(.bottom, 84, for: .scrollContent)
        .accessibilityIdentifier("workspace-jobs-list")
        .refreshable {
            await refreshAll()
        }
        .task {
            await refreshAll()
        }
        .sheet(item: $selectedTarget) { target in
            if let job = target.model.jobs.first(where: { $0.id == target.jobID }) {
                JobDetailSheet(
                    agentName: target.agent.name,
                    job: job,
                    model: target.model,
                    onEditInChat: { prompt in
                        selectedTarget = nil
                        workspace.openMainChatWithDraft(target.agent.id, draft: prompt)
                    },
                    onDeleted: {
                        selectedTarget = nil
                    }
                )
            }
        }
        .confirmationDialog(
            "Delete \"\(pendingDelete?.job.name ?? "job")\"?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { item in
            Button("Delete Job", role: .destructive) {
                deleteJob(item.job, on: item.model)
                pendingDelete = nil
            }
        } message: { _ in
            Text("Removes this scheduled job from the agent host.")
        }
    }

    private var filterRow: some View {
        HStack(spacing: 8) {
            ForEach(StatusFilter.allCases) { item in
                let selected = filter == item
                let count: Int = {
                    switch item {
                    case .all: totalJobsCount
                    case .active: activeJobsCount
                    case .paused: pausedJobsCount
                    }
                }()
                Button {
                    withAnimation(.snappy(duration: 0.2)) { filter = item }
                } label: {
                    Text("\(item.rawValue) · \(count)")
                        .font(.caption.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? ChatTheme.background : ChatTheme.muted)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 30)
                        .background(selected ? ChatTheme.ink : ChatTheme.surface, in: Capsule())
                        .overlay {
                            if !selected {
                                Capsule().strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("jobs-filter-\(item.rawValue.lowercased())")
            }
            Spacer(minLength: 0)
        }
    }

    private func agentSectionHeader(agent: WorkspaceAgent, activeCount: Int, totalCount: Int) -> some View {
        HStack(spacing: 10) {
            AgentAvatar(agent: agent, size: 22, working: false)
            Text(agent.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.ink)
            Text(activeCount == totalCount ? "\(totalCount)" : "\(activeCount)/\(totalCount)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(ChatTheme.muted)
            Spacer(minLength: 8)
            Button {
                workspace.openMainChatWithDraft(agent.id, draft: "Schedule a new job to ")
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChatTheme.muted)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New job for \(agent.name)")
            .accessibilityIdentifier("jobs-new-for-\(agent.id)")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 7)
        .background(ChatTheme.background)
    }

    private var loadingState: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Loading scheduled jobs…")
                .font(.subheadline)
                .foregroundStyle(ChatTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RiptideIcon(glyph: .jobs, size: 17, weight: 1.5)
                    .foregroundStyle(ChatTheme.muted)
                Text(filter == .all ? "No scheduled jobs" : "No \(filter.rawValue.lowercased()) jobs")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
            }
            Text("Ask any agent in chat to schedule a cron or recurring task.")
                .font(.footnote)
                .foregroundStyle(ChatTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
        }
    }

    private func refreshAll() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        actionError = nil
        let models = agentEntries.map(\.model)
        await withTaskGroup(of: Void.self) { group in
            for model in models {
                group.addTask {
                    _ = try? await model.loadJobs()
                }
            }
        }
    }

    private func togglePause(_ job: AgentJob, on model: AgentChatModel) {
        actionError = nil
        Task {
            do {
                _ = try await model.mutateJob(job.id, action: job.isPaused ? .resume : .pause)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func deleteJob(_ job: AgentJob, on model: AgentChatModel) {
        actionError = nil
        Task {
            do {
                _ = try await model.mutateJob(job.id, action: .delete)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

/// Per-agent scheduled jobs sheet presented from ChatScreen's menu, AgentGrid's context menu,
/// or an inline ChatJobCardView's "All jobs" button.
struct AgentJobsSheet: View {
    let agentName: String
    let model: AgentChatModel
    var highlightedJobID: String? = nil
    var onEditInChat: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var loadError: String?
    @State private var selectedJobID: String?
    @State private var pendingDelete: AgentJob?

    private var jobs: [AgentJob] { model.jobs }

    var body: some View {
        NavigationStack {
            Group {
                if loading && model.jobsSnapshot == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading \(agentName) jobs…")
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.jobsSnapshot?.supported == false {
                    ContentUnavailableView(
                        "Jobs unavailable",
                        systemImage: "clock.badge.questionmark",
                        description: Text(model.jobsSnapshot?.unavailableMessage ?? "This agent does not report scheduled jobs.")
                    )
                } else if jobs.isEmpty {
                    ContentUnavailableView {
                        Label("No scheduled jobs", systemImage: "clock")
                    } description: {
                        Text("Ask \(agentName) in chat to schedule a cron or recurring task.")
                    } actions: {
                        if let onEditInChat {
                            Button("Schedule in chat") {
                                dismiss()
                                onEditInChat("Schedule a new job to ")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(ChatTheme.sidebarAccent)
                        }
                    }
                } else {
                    List {
                        if let loadError {
                            Section {
                                Text(loadError)
                                    .font(.footnote)
                                    .foregroundStyle(ChatTheme.warning)
                                    .listRowBackground(ChatTheme.surface)
                            }
                        }

                        Section {
                            ForEach(jobs) { job in
                                JobSummaryRow(job: job, highlighted: job.id == highlightedJobID) {
                                    selectedJobID = job.id
                                }
                                .listRowBackground(ChatTheme.surface)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    if model.jobsSnapshot?.canMutate != false {
                                        Button("Delete", role: .destructive) {
                                            pendingDelete = job
                                        }
                                        Button {
                                            togglePause(job)
                                        } label: {
                                            Label(job.isPaused ? "Resume" : "Pause",
                                                  systemImage: job.isPaused ? "play.fill" : "pause.fill")
                                        }
                                        .tint(job.isPaused ? ChatTheme.sidebarAccent : ChatTheme.muted)
                                    }
                                }
                            }
                        } header: {
                            let active = jobs.count { !$0.isPaused }
                            Text(active == jobs.count ? "\(jobs.count) active" : "\(active) active · \(jobs.count - active) paused")
                                .textCase(nil)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .refreshable {
                        await refresh()
                    }
                }
            }
            .background(ChatTheme.background)
            .navigationTitle("\(agentName) Jobs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                    .accessibilityLabel("Refresh jobs")
                    .accessibilityIdentifier("agent-jobs-refresh")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let onEditInChat {
                        Button {
                            dismiss()
                            onEditInChat("Schedule a new job to ")
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Schedule new job in chat")
                        .accessibilityIdentifier("agent-jobs-new")
                    }
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("agent-jobs-done")
                }
            }
            .navigationDestination(item: $selectedJobID) { jobID in
                if let job = jobs.first(where: { $0.id == jobID }) {
                    JobDetailContent(
                        agentName: agentName,
                        job: job,
                        model: model,
                        onEditInChat: { prompt in
                            dismiss()
                            onEditInChat?(prompt)
                        },
                        onDeleted: {
                            selectedJobID = nil
                        }
                    )
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("agent-jobs-sheet")
        .task {
            await refresh()
            if let highlightedJobID, jobs.contains(where: { $0.id == highlightedJobID }) {
                selectedJobID = highlightedJobID
            }
        }
        .confirmationDialog(
            "Delete \"\(pendingDelete?.name ?? "job")\"?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { job in
            Button("Delete Job", role: .destructive) {
                deleteJob(job)
                pendingDelete = nil
            }
        } message: { _ in
            Text("Removes this scheduled job from the agent host.")
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            _ = try await model.loadJobs()
        } catch {
            if !Task.isCancelled {
                loadError = error.localizedDescription
            }
        }
    }

    private func togglePause(_ job: AgentJob) {
        loadError = nil
        Task {
            do {
                _ = try await model.mutateJob(job.id, action: job.isPaused ? .resume : .pause)
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    private func deleteJob(_ job: AgentJob) {
        loadError = nil
        Task {
            do {
                _ = try await model.mutateJob(job.id, action: .delete)
            } catch {
                loadError = error.localizedDescription
            }
        }
    }
}

/// Shared job row used in both WorkspaceJobsView and AgentJobsSheet.
private struct JobSummaryRow: View {
    let job: AgentJob
    var highlighted: Bool = false
    let onTap: () -> Void

    private var statusColor: Color {
        if job.hasLastRunFailure { return ChatTheme.warning }
        if job.isPaused { return ChatTheme.muted.opacity(0.6) }
        return ChatTheme.sidebarAccent
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 12) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .padding(.top, 6)

                VStack(alignment: .leading, spacing: 4) {
                    Text(job.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(job.isPaused ? ChatTheme.muted : ChatTheme.ink)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(job.schedule.displayWithTimezone)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(job.isPaused ? ChatTheme.muted : ChatTheme.ink.opacity(0.76))
                            .lineLimit(1)
                            .layoutPriority(1)

                        if job.schedule.kind == .cron, let expr = job.schedule.expr, expr != job.schedule.display {
                            Text(expr)
                                .font(.caption2.monospaced())
                                .foregroundStyle(ChatTheme.muted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(ChatTheme.raised, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }

                    HStack(spacing: 8) {
                        if job.hasLastRunFailure {
                            Text("Last run failed")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(ChatTheme.warning)
                        } else if job.isPaused {
                            Text("Paused")
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                        } else if let next = job.nextRunAt {
                            Text("Next \(AgentJobFormatters.nextRunShort(next))")
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                        }

                        if let last = job.lastRunAt, !job.hasLastRunFailure {
                            Text("· Ran \(AgentJobFormatters.relativePast(last))")
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted.opacity(0.85))
                        }
                    }
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                RiptideIcon(glyph: .chevronRight, size: 12, weight: 1.6)
                    .foregroundStyle(ChatTheme.muted.opacity(0.7))
                    .padding(.top, 5)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("job-row-\(job.id)")
    }
}

/// Standalone sheet wrapper for JobDetailContent when opened directly from WorkspaceJobsView.
struct JobDetailSheet: View {
    let agentName: String
    let job: AgentJob
    let model: AgentChatModel
    let onEditInChat: (String) -> Void
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            JobDetailContent(
                agentName: agentName,
                job: job,
                model: model,
                onEditInChat: onEditInChat,
                onDeleted: onDeleted
            )
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("job-detail-done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// Detailed view of a single scheduled job with live Pause/Resume, Run Now, Edit in Chat, and Delete.
private struct JobDetailContent: View {
    let agentName: String
    let job: AgentJob
    let model: AgentChatModel
    let onEditInChat: (String) -> Void
    let onDeleted: () -> Void

    @State private var busyAction: AgentJobMutationAction?
    @State private var runFeedback = false
    @State private var errorMessage: String?
    @State private var confirmingDelete = false

    private var currentJob: AgentJob {
        model.jobs.first(where: { $0.id == job.id }) ?? job
    }

    private var canMutate: Bool { model.jobsSnapshot?.canMutate ?? true }
    private var canRunNow: Bool { model.jobsSnapshot?.canRunNow ?? false }

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.warning)
                        .listRowBackground(ChatTheme.surface)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        let color: Color = currentJob.hasLastRunFailure ? ChatTheme.warning
                            : (currentJob.isPaused ? ChatTheme.muted : ChatTheme.sidebarAccent)
                        Circle().fill(color).frame(width: 8, height: 8)
                        Text(currentJob.status.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(color)
                        Spacer(minLength: 8)
                        if let expr = currentJob.schedule.expr {
                            Text(expr)
                                .font(.caption.monospaced())
                                .foregroundStyle(ChatTheme.muted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(ChatTheme.raised, in: Capsule())
                        }
                    }

                    Text(currentJob.schedule.displayWithTimezone)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)

                    if let next = currentJob.nextRunAt, !currentJob.isPaused {
                        Text("Next run \(AgentJobFormatters.nextRunShort(next)) · \(AgentJobFormatters.absoluteDateTime(next))")
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.muted)
                    }

                    if let completed = currentJob.repeatCompleted {
                        let repeatLabel = currentJob.repeatTimes.map { "\(completed) of \($0) runs completed" }
                            ?? "\(completed) \(completed == 1 ? "run" : "runs") completed"
                        Text(repeatLabel)
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
                .padding(.vertical, 4)
                .listRowBackground(ChatTheme.surface)

                actionsBar
                    .listRowBackground(ChatTheme.surface)
            }

            if let prompt = currentJob.prompt, !prompt.isEmpty {
                Section {
                    Text(prompt)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.ink.opacity(0.92))
                        .textSelection(.enabled)
                        .lineSpacing(3)
                        .padding(.vertical, 2)
                        .listRowBackground(ChatTheme.surface)
                } header: {
                    Text("Prompt")
                        .textCase(nil)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                }
            }

            if currentJob.lastRunAt != nil || currentJob.lastError != nil || currentJob.lastOutputPreview != nil {
                Section {
                    if let last = currentJob.lastRunAt {
                        LabeledContent("Last run") {
                            Text(AgentJobFormatters.relativePast(last))
                                .foregroundStyle(ChatTheme.muted)
                        }
                        .listRowBackground(ChatTheme.surface)
                    }
                    if let status = currentJob.lastStatus {
                        LabeledContent("Result") {
                            Text(status)
                                .foregroundStyle(currentJob.hasLastRunFailure ? ChatTheme.warning : ChatTheme.sidebarAccent)
                        }
                        .listRowBackground(ChatTheme.surface)
                    }
                    if let err = currentJob.lastError {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.warning)
                            .listRowBackground(ChatTheme.surface)
                    }
                    if let preview = currentJob.lastOutputPreview {
                        Text(preview)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.ink.opacity(0.84))
                            .textSelection(.enabled)
                            .listRowBackground(ChatTheme.surface)
                    }
                } header: {
                    Text("Last Run")
                        .textCase(nil)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                }
            }

            Section {
                LabeledContent("Agent", value: agentName)
                    .listRowBackground(ChatTheme.surface)
                if let deliver = currentJob.deliver {
                    LabeledContent("Delivery", value: deliver)
                        .listRowBackground(ChatTheme.surface)
                }
                if !currentJob.skills.isEmpty {
                    LabeledContent("Skills", value: currentJob.skills.joined(separator: ", "))
                        .listRowBackground(ChatTheme.surface)
                }
                if let modelName = currentJob.model {
                    LabeledContent("Model", value: modelName)
                        .listRowBackground(ChatTheme.surface)
                }
                if let script = currentJob.script {
                    LabeledContent("Script", value: script)
                        .listRowBackground(ChatTheme.surface)
                }
                LabeledContent("Job ID") {
                    Text(currentJob.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(ChatTheme.muted)
                        .textSelection(.enabled)
                }
                .listRowBackground(ChatTheme.surface)
            } header: {
                Text("Details")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }

            if canMutate {
                Section {
                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                            Text("Delete Job")
                        }
                        .foregroundStyle(ChatTheme.warning)
                    }
                    .disabled(busyAction != nil)
                    .listRowBackground(ChatTheme.surface)
                    .accessibilityIdentifier("job-detail-delete")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .navigationTitle(currentJob.name)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("job-detail-screen")
        .confirmationDialog(
            "Delete \"\(currentJob.name)\"?",
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Job", role: .destructive) {
                runAction(.delete)
            }
        } message: {
            Text("Removes this scheduled job from \(agentName).")
        }
    }

    private var actionsBar: some View {
        HStack(spacing: 8) {
            if canMutate {
                let isPaused = currentJob.isPaused
                let action: AgentJobMutationAction = isPaused ? .resume : .pause
                Button {
                    runAction(action)
                } label: {
                    HStack(spacing: 5) {
                        if busyAction == action {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: isPaused ? "play.fill" : "pause.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        Text(isPaused ? "Resume" : "Pause")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .foregroundStyle(isPaused ? ChatTheme.background : ChatTheme.ink)
                    .background(isPaused ? ChatTheme.sidebarAccent : ChatTheme.raised, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busyAction != nil)
                .accessibilityIdentifier("job-detail-toggle")
            }

            if canRunNow && !currentJob.isPaused {
                Button {
                    runAction(.run)
                } label: {
                    HStack(spacing: 5) {
                        if busyAction == .run {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: runFeedback ? "checkmark" : "bolt.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        Text(runFeedback ? "Triggered" : "Run now")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .foregroundStyle(runFeedback ? ChatTheme.sidebarAccent : ChatTheme.ink)
                    .background(ChatTheme.raised, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busyAction != nil)
                .accessibilityIdentifier("job-detail-run")
            }

            Button {
                onEditInChat(currentJob.editDraftPrompt)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bubble.left")
                        .font(.caption2.weight(.semibold))
                    Text("Edit in chat")
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 38)
                .foregroundStyle(ChatTheme.ink)
                .background(ChatTheme.raised, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("job-detail-edit-chat")
        }
        .padding(.vertical, 4)
    }

    private func runAction(_ action: AgentJobMutationAction) {
        guard busyAction == nil else { return }
        busyAction = action
        errorMessage = nil
        Task {
            defer { busyAction = nil }
            do {
                _ = try await model.mutateJob(currentJob.id, action: action)
                if action == .delete {
                    onDeleted()
                } else if action == .run {
                    runFeedback = true
                    try? await Task.sleep(for: .seconds(2))
                    runFeedback = false
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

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
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 27, bottom: 4, trailing: 27))
            }

            if totalJobsCount > 0 && (pausedJobsCount > 0 || filter != .all) {
                filterRow
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 27, bottom: 10, trailing: 27))
            }

            if populated.isEmpty {
                if anyLoading {
                    loadingState
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 12, leading: 27, bottom: 12, trailing: 27))
                } else {
                    emptyState
                        .listRowBackground(Color.clear)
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
                            .listRowBackground(Color.clear)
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
                        agentSectionHeader(agent: entry.agent, jobCount: jobs.count)
                            .textCase(nil)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .contentMargins(.bottom, 100, for: .scrollContent)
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
        HStack(spacing: 22) {
            ForEach(StatusFilter.allCases) { item in
                let selected = filter == item
                let count = item == .all ? totalJobsCount : (item == .active ? activeJobsCount : pausedJobsCount)
                Button {
                    filter = item
                } label: {
                    HStack(spacing: 5) {
                        Text(item.rawValue).font(.subheadline.weight(selected ? .semibold : .regular))
                        Text(count, format: .number).font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(selected ? ChatTheme.sidebarAccent : ChatTheme.muted)
                    .frame(minHeight: 44)
                    .overlay(alignment: .bottom) {
                        if selected { Capsule().fill(ChatTheme.sidebarAccent).frame(height: 1.5) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("jobs-filter-\(item.rawValue.lowercased())")
            }
        }
    }

    private func agentSectionHeader(agent: WorkspaceAgent, jobCount: Int) -> some View {
        HStack(spacing: 10) {
            AgentAvatar(agent: agent, size: 30)
            Text(agent.name)
                .font(.headline).tracking(-0.3)
                .foregroundStyle(ChatTheme.ink)
            Text(jobCount, format: .number)
                .font(.caption.monospacedDigit())
                .foregroundStyle(ChatTheme.muted)
            Spacer()
            Button {
                workspace.openMainChatWithDraft(agent.id, draft: "Schedule a new job to ")
            } label: {
                Image(systemName: "plus")
                    .font(.footnote.weight(.medium))
                    .frame(width: 30, height: 30)
                    .chatGlass(in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(ChatTheme.muted)
            .accessibilityLabel("New job for \(agent.name)")
            .accessibilityIdentifier("jobs-new-for-\(agent.id)")
        }
        .padding(.vertical, 3)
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
            Text("Tell an agent what to do and when.")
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
                        Text("Tell \(agentName) what to do and when.")
                    } actions: {
                        if let onEditInChat {
                            Button("Schedule in chat") {
                                dismiss()
                                onEditInChat("Schedule a new job to ")
                            }
                            .buttonStyle(.bordered)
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
                                    .listRowBackground(Color.clear)
                            }
                        }

                        Section {
                            ForEach(jobs) { job in
                                JobSummaryRow(job: job) {
                                    selectedJobID = job.id
                                }
                                .listRowBackground(Color.clear)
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
                            HStack(spacing: 12) {
                                MoonpoolPearl(id: model.target.id).frame(width: 38, height: 38)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(agentName).font(.title3.weight(.medium)).tracking(-0.4)
                                        .foregroundStyle(ChatTheme.ink)
                                    Text("\(jobs.count) scheduled \(jobs.count == 1 ? "job" : "jobs")")
                                        .font(.subheadline).foregroundStyle(ChatTheme.muted)
                                }
                            }
                            .textCase(nil)
                            .padding(.vertical, 9)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable {
                        await refresh()
                    }
                }
            }
            .background(ChatTheme.background)
            .navigationTitle("Scheduled jobs")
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
        .moonpoolColorScheme()
        .presentationDetents([.large, .medium])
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
    let onTap: () -> Void

    private var statusColor: Color {
        if job.hasLastRunFailure { return ChatTheme.warning }
        if job.isPaused { return ChatTheme.muted.opacity(0.6) }
        return ChatTheme.sidebarAccent
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 12) {
                JobLight(color: statusColor)
                    .padding(.top, 7)
                VStack(alignment: .leading, spacing: 5) {
                    Text(job.name)
                        .font(.body.weight(.medium)).tracking(-0.2)
                        .foregroundStyle(ChatTheme.ink)
                    Text(job.schedule.displayWithTimezone)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                    if job.hasLastRunFailure {
                        Text("Last run failed").foregroundStyle(ChatTheme.warning)
                    } else if job.status != .active || job.isPaused {
                        Text(job.isPaused && job.status == .active ? "Paused" : job.status.label)
                    } else if let next = job.nextRunAt {
                        Text(AgentJobFormatters.nextRunShort(next, timezone: job.schedule.timezone))
                    }
                }
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
                Spacer(minLength: 8)

                RiptideIcon(glyph: .chevronRight, size: 12, weight: 1.6)
                    .foregroundStyle(ChatTheme.muted.opacity(0.7))
                    .padding(.top, 5)
            }
            .padding(.vertical, 14)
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
        .moonpoolColorScheme()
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
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        JobLight(color: statusColor)
                        Text(currentJob.status.label)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(statusColor)
                    }
                    Text(currentJob.name)
                        .font(.title2.weight(.semibold)).tracking(-0.7)
                        .foregroundStyle(ChatTheme.ink)
                    Text(currentJob.schedule.displayWithTimezone)
                        .font(.title3).tracking(-0.4)
                        .foregroundStyle(ChatTheme.sidebarAccent)
                    if let next = currentJob.nextRunAt, !currentJob.isPaused {
                        Text(AgentJobFormatters.nextRunShort(next, timezone: currentJob.schedule.timezone))
                            .font(.subheadline)
                    }
                }
                actionsBar
                if let errorMessage { Text(errorMessage).foregroundStyle(ChatTheme.warning) }
                if let prompt = currentJob.prompt, !prompt.isEmpty {
                    detailSection("Instructions") {
                        Text(prompt).font(.body).foregroundStyle(ChatTheme.ink)
                            .textSelection(.enabled).lineSpacing(3)
                    }
                }
                if currentJob.lastRunAt != nil || currentJob.lastError != nil || currentJob.lastOutputPreview != nil || currentJob.repeatCompleted != nil {
                    detailSection("Activity") {
                        if let last = currentJob.lastRunAt {
                            LabeledContent("Last run", value: AgentJobFormatters.absoluteDateTime(last))
                        }
                        if let result = currentJob.lastStatus {
                            LabeledContent("Result", value: result)
                                .foregroundStyle(currentJob.hasLastRunFailure ? ChatTheme.warning : ChatTheme.ink)
                        }
                        if let count = currentJob.repeatCompleted {
                            LabeledContent("Completed runs", value: currentJob.repeatTimes.map { "\(count) of \($0)" } ?? "\(count)")
                        }
                        if let error = currentJob.lastError { Text(error).foregroundStyle(ChatTheme.warning) }
                        if let preview = currentJob.lastOutputPreview { Text(preview).textSelection(.enabled) }
                    }
                }
                if let delivery = currentJob.deliver { LabeledContent("Delivery", value: delivery) }
                if canMutate {
                    Button("Delete job", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                        .foregroundStyle(ChatTheme.warning)
                        .disabled(busyAction != nil)
                        .accessibilityIdentifier("job-detail-delete")
                }
                DisclosureGroup("Technical details") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Job ID", value: currentJob.id)
                        if let expr = currentJob.schedule.expr { LabeledContent("Schedule expression", value: expr) }
                        if !currentJob.skills.isEmpty { LabeledContent("Skills", value: currentJob.skills.joined(separator: ", ")) }
                        if let name = currentJob.model { LabeledContent("Model", value: name) }
                        if let script = currentJob.script { LabeledContent("Script", value: script) }
                    }
                    .textSelection(.enabled)
                    .padding(.top, 12)
                }
                .tint(ChatTheme.muted)
            }
            .font(.subheadline)
            .foregroundStyle(ChatTheme.muted)
            .frame(maxWidth: ChatTheme.readingWidth, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.vertical, 24)
        }
        .background {
            ChatTheme.background.ignoresSafeArea()
            RadialGradient(colors: [ChatTheme.sidebarAccent.opacity(0.09), .clear],
                           center: .topLeading, startRadius: 8, endRadius: 260)
                .ignoresSafeArea()
        }
        .navigationTitle(agentName)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("job-detail-screen")
        .confirmationDialog("Delete \"\(currentJob.name)\"?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Job", role: .destructive) { runAction(.delete) }
        } message: {
            Text("Removes this scheduled job from \(agentName).")
        }
    }

    private var statusColor: Color {
        currentJob.hasLastRunFailure ? ChatTheme.warning : (currentJob.isPaused ? ChatTheme.muted : ChatTheme.sidebarAccent)
    }

    private func detailSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(ChatTheme.sidebarDivider).frame(height: 0.5)
                .padding(.bottom, 4)
            Text(title).font(.footnote.weight(.semibold))
            content()
        }
    }

    private var actionsBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { controls }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) { controls }
        }
    }

    @ViewBuilder private var controls: some View {
        if canMutate {
            let paused = currentJob.isPaused
            let action: AgentJobMutationAction = paused ? .resume : .pause
            JobPill(title: paused ? "Resume" : "Pause", symbol: paused ? "play" : "pause", busy: busyAction == action) {
                runAction(action)
            }
            .disabled(busyAction != nil)
            .accessibilityIdentifier("job-detail-toggle")
        }
        if canRunNow && !currentJob.isPaused {
            JobPill(title: runFeedback ? "Triggered" : "Run now", symbol: runFeedback ? "checkmark" : "play", busy: busyAction == .run) {
                runAction(.run)
            }
            .disabled(busyAction != nil)
            .accessibilityIdentifier("job-detail-run")
        }
        JobPill(title: "Edit in chat", symbol: "bubble.left") { onEditInChat(currentJob.editDraftPrompt) }
            .accessibilityIdentifier("job-detail-edit-chat")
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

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
        JobsListSkeleton(showAgentHeader: true, rows: 3)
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
                    List {
                        Section {
                            JobsListSkeleton(showAgentHeader: false, rows: 4)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(ChatTheme.background)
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
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { dismiss() }
                                .accessibilityIdentifier("agent-jobs-done")
                        }
                    }
                }
            }
        }
        .moonpoolColorScheme()
        .presentationDetents([.large, .medium])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("agent-jobs-sheet")
        .task {
            await refresh()
            if let highlightedJobID {
                let matched = jobs.first(where: { $0.id == highlightedJobID })
                    ?? jobs.first(where: { $0.name.localizedCaseInsensitiveCompare(highlightedJobID) == .orderedSame })
                if let matched {
                    selectedJobID = matched.id
                }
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
    @State private var detent: PresentationDetent = .large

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
        .presentationDetents([.medium, .large], selection: $detent)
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
    @State private var signetOverview: SignetOverview?
    @State private var showingMandateEditor = false

    private var currentJob: AgentJob {
        model.jobs.first(where: { $0.id == job.id }) ?? job
    }

    private var canMutate: Bool { model.jobsSnapshot?.canMutate ?? true }
    private var canRunNow: Bool { model.jobsSnapshot?.canRunNow ?? false }

    private struct DetailRowItem: Identifiable {
        let id: String
        let label: String
        let value: String
        let valueColor: Color?
        let monospaced: Bool
        let monospacedDigits: Bool

        init(
            _ label: String,
            value: String,
            valueColor: Color? = nil,
            monospaced: Bool = false,
            monospacedDigits: Bool = false
        ) {
            self.id = label
            self.label = label
            self.value = value
            self.valueColor = valueColor
            self.monospaced = monospaced
            self.monospacedDigits = monospacedDigits
        }
    }

    private var parsedOutput: AgentJobOutput? { currentJob.parsedLastOutput }

    private var trimmedError: String? {
        guard let raw = currentJob.lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private var trimmedPrompt: String? {
        guard let raw = currentJob.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private var hasOutputContent: Bool {
        trimmedError != nil || !(parsedOutput?.body.isEmpty ?? true)
    }

    private var activityRows: [DetailRowItem] {
        var rows: [DetailRowItem] = []
        if let last = currentJob.lastRunAt {
            rows.append(DetailRowItem("Last run", value: AgentJobFormatters.absoluteDateTime(last), monospacedDigits: true))
        }
        if let result = currentJob.lastStatusLabel {
            rows.append(DetailRowItem(
                "Result",
                value: result,
                valueColor: currentJob.hasLastRunFailure ? ChatTheme.warning : ChatTheme.ink
            ))
        }
        if let count = currentJob.repeatCompleted {
            let value = currentJob.repeatTimes.map { "\(count) of \($0)" } ?? "\(count)"
            rows.append(DetailRowItem("Completed runs", value: value, monospacedDigits: true))
        }
        if let delivery = currentJob.deliveryLabel {
            rows.append(DetailRowItem("Delivery", value: delivery))
        }
        return rows
    }

    private var activitySectionTitle: String {
        let hasRunInfo = currentJob.lastRunAt != nil || currentJob.lastStatusLabel != nil || currentJob.repeatCompleted != nil
        return hasRunInfo ? "Activity" : "Details"
    }

    private var technicalRows: [DetailRowItem] {
        var rows: [DetailRowItem] = [
            DetailRowItem("Job ID", value: currentJob.id, monospaced: true),
        ]
        if let mode = currentJob.executionModeLabel {
            rows.append(DetailRowItem("Mode", value: mode))
        }
        if let expr = currentJob.schedule.expr {
            rows.append(DetailRowItem("Schedule", value: expr, monospaced: true))
        }
        if let name = currentJob.model {
            rows.append(DetailRowItem("Model", value: name))
        }
        if !currentJob.skills.isEmpty {
            rows.append(DetailRowItem("Skills", value: currentJob.skills.joined(separator: ", ")))
        }
        if let script = currentJob.script {
            rows.append(DetailRowItem("Script", value: script, monospaced: true))
        }
        if let deliverRaw = currentJob.deliverRaw,
           deliverRaw.caseInsensitiveCompare(currentJob.deliveryLabel ?? "") != .orderedSame {
            rows.append(DetailRowItem("Delivery target", value: deliverRaw, monospaced: true))
        }
        if let rawStatus = currentJob.lastStatus,
           rawStatus.caseInsensitiveCompare(currentJob.lastStatusLabel ?? "") != .orderedSame {
            rows.append(DetailRowItem("Raw status", value: rawStatus, monospaced: true))
        }
        if let extra = parsedOutput?.extraMetadata {
            for item in extra {
                rows.append(DetailRowItem(item.key, value: item.value))
            }
        }
        return rows
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 10) {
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
                            .foregroundStyle(ChatTheme.muted)
                    }
                }

                actionsBar

                signetMandateCard

                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .padding(.top, 2)
                        Text(errorMessage)
                            .font(.subheadline)
                    }
                    .foregroundStyle(ChatTheme.warning)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ChatTheme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if hasOutputContent {
                    detailSection("Latest output") {
                        detailCard {
                            VStack(alignment: .leading, spacing: 12) {
                                if let error = trimmedError {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.footnote)
                                            .padding(.top, 2)
                                        Text(error)
                                            .font(.subheadline)
                                            .textSelection(.enabled)
                                    }
                                    .foregroundStyle(ChatTheme.warning)
                                }
                                if trimmedError != nil, let body = parsedOutput?.body, !body.isEmpty {
                                    Rectangle()
                                        .fill(ChatTheme.sidebarDivider)
                                        .frame(height: 0.5)
                                }
                                if let body = parsedOutput?.body, !body.isEmpty {
                                    ChatMarkdown(source: body)
                                        .font(.subheadline)
                                        .foregroundStyle(ChatTheme.ink)
                                        .accessibilityIdentifier("job-detail-output-markdown")
                                }
                            }
                            .padding(16)
                        }
                    }
                }

                if let prompt = trimmedPrompt {
                    detailSection("Instructions") {
                        detailCard {
                            ChatMarkdown(source: prompt)
                                .font(.subheadline)
                                .foregroundStyle(ChatTheme.ink)
                                .padding(16)
                                .accessibilityIdentifier("job-detail-instructions-markdown")
                        }
                    }
                }

                if !activityRows.isEmpty {
                    detailSection(activitySectionTitle) {
                        detailCard {
                            VStack(spacing: 0) {
                                ForEach(Array(activityRows.enumerated()), id: \.element.id) { index, row in
                                    if index > 0 {
                                        Rectangle()
                                            .fill(ChatTheme.sidebarDivider)
                                            .frame(height: 0.5)
                                            .padding(.leading, 16)
                                    }
                                    detailRow(row)
                                }
                            }
                        }
                    }
                }

                detailCard {
                    DisclosureGroup {
                        VStack(spacing: 0) {
                            ForEach(Array(technicalRows.enumerated()), id: \.element.id) { index, row in
                                Rectangle()
                                    .fill(ChatTheme.sidebarDivider)
                                    .frame(height: 0.5)
                                detailRow(row, horizontalPadding: 0)
                            }
                        }
                        .textSelection(.enabled)
                        .padding(.top, 8)
                    } label: {
                        Text("Technical details")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                    }
                    .tint(ChatTheme.muted)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                }

                if canMutate {
                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        Label("Delete job", systemImage: "trash")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.warning)
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.plain)
                    .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                    }
                    .disabled(busyAction != nil)
                    .accessibilityIdentifier("job-detail-delete")
                }
            }
            .frame(maxWidth: ChatTheme.readingWidth, alignment: .leading)
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.vertical, 20)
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
        .task(id: currentJob.id) {
            await loadSignetMandate()
        }
        .sheet(isPresented: $showingMandateEditor) {
            let resolvedAgent = signetOverview?.resolveAgentID(
                workspaceAgentName: agentName,
                workspaceAgentID: model.target.id
            )
            let existing = signetOverview?.cronMandate(forJobID: currentJob.id, agentID: resolvedAgent)
            SignetCronMandateEditorSheet(
                model: model,
                agents: signetOverview?.agents ?? [],
                overview: signetOverview,
                fixedAgentID: resolvedAgent,
                existingMandate: existing,
                initialJobID: currentJob.id,
                initialName: currentJob.name,
                initialInstruction: trimmedPrompt ?? "",
                onSaved: { _ in
                    Task { await loadSignetMandate() }
                },
                onDeleted: { _ in
                    Task { await loadSignetMandate() }
                }
            )
        }
        .confirmationDialog("Delete \"\(currentJob.name)\"?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Job", role: .destructive) { runAction(.delete) }
        } message: {
            Text("Removes this scheduled job from \(agentName).")
        }
    }

    private var statusColor: Color {
        currentJob.hasLastRunFailure ? ChatTheme.warning : (currentJob.isPaused ? ChatTheme.muted : ChatTheme.sidebarAccent)
    }

    private var activeSignetMandate: SignetCronMandateRecord? {
        guard let signetOverview else { return nil }
        let resolvedAgent = signetOverview.resolveAgentID(
            workspaceAgentName: agentName,
            workspaceAgentID: model.target.id
        )
        return signetOverview.cronMandate(forJobID: currentJob.id, agentID: resolvedAgent)
    }

    @ViewBuilder
    private var signetMandateCard: some View {
        if signetOverview != nil {
            let mandate = activeSignetMandate
            let isSealed = mandate?.isActiveAndValid == true
            detailSection("Signet Mandate") {
                detailCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: isSealed ? "checkmark.shield.fill" : "lock.shield")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(isSealed ? ChatTheme.sidebarAccent : ChatTheme.attention)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(isSealed ? "Sealed with Face ID" : "No cron mandate")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(ChatTheme.ink)
                                if let mandate, isSealed {
                                    Text("\(mandate.allowedTools.count) write tools · max \(mandate.maxWritesPerRun)/run")
                                        .font(.caption)
                                        .foregroundStyle(ChatTheme.muted)
                                } else {
                                    Text("External writes stay blocked until sealed.")
                                        .font(.caption)
                                        .foregroundStyle(ChatTheme.muted)
                                }
                            }

                            Spacer(minLength: 8)

                            Button(isSealed ? "Manage" : "Seal") {
                                showingMandateEditor = true
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSealed ? ChatTheme.sidebarAccent : ChatTheme.background)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                isSealed ? ChatTheme.sidebarAccent.opacity(0.14) : ChatTheme.sidebarAccent,
                                in: Capsule()
                            )
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("job-detail-signet-mandate-button")
                        }

                        if !isSealed {
                            Button {
                                onEditInChat("Check if my scheduled job \"\(currentJob.name)\" (job ID `\(currentJob.id)`) needs Agent Signet permissions, and propose a Cron Mandate card for me to seal.")
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkles")
                                        .font(.caption2.weight(.semibold))
                                    Text("Ask \(agentName) to draft mandate")
                                        .font(.caption.weight(.medium))
                                }
                                .foregroundStyle(ChatTheme.sidebarAccent)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("job-detail-ask-agent-mandate")
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private func loadSignetMandate() async {
        signetOverview = try? await model.readSignetOverview()
    }

    private func detailSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ChatTheme.muted)
                .padding(.horizontal, 4)
            content()
        }
    }

    private func detailCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ChatTheme.surface, in: shape)
            .overlay {
                shape.strokeBorder(ChatTheme.border, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    private func detailRow(_ row: DetailRowItem, horizontalPadding: CGFloat = 16) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(row.label)
                .font(.subheadline)
                .foregroundStyle(ChatTheme.muted)
            Spacer(minLength: 8)
            Group {
                if row.monospaced {
                    Text(row.value)
                        .font(.system(.footnote, design: .monospaced))
                } else if row.monospacedDigits {
                    Text(row.value)
                        .font(.subheadline.monospacedDigit())
                } else {
                    Text(row.value)
                        .font(.subheadline)
                }
            }
            .foregroundStyle(row.valueColor ?? ChatTheme.ink)
            .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 12)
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

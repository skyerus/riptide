import RiptideCore
import SwiftUI

enum CodexWorkflowSheet: String, Identifiable {
    case status, goal, review
    var id: Self { self }
}

struct CodexWorkflowMenu: View {
    let session: CodexWorkspaceSession
    let open: (CodexWorkflowSheet) -> Void
    let compact: () -> Void

    var body: some View {
        Menu("Chat tools", systemImage: "slider.horizontal.3") {
            if session.planAvailable {
                Button {
                    Task { await session.setPlanMode(session.collaborationMode != .plan) }
                } label: {
                    Label("Plan Mode", systemImage: session.collaborationMode == .plan ? "checkmark" : "list.bullet.clipboard")
                }
                .disabled(!session.canStartWorkflow)
                .accessibilityIdentifier("codex-plan-mode")
            }
            if session.goalsAvailable {
                Button("Goal", systemImage: "target") { open(.goal) }
                    .accessibilityIdentifier("codex-chat-goal")
            }
            Button("Review Changes", systemImage: "checklist") { open(.review) }
                .disabled(!session.canStartWorkflow)
                .accessibilityIdentifier("codex-chat-review")
            Button("Compact Context", systemImage: "arrow.down.right.and.arrow.up.left", action: compact)
                .disabled(!session.canStartWorkflow)
                .accessibilityIdentifier("codex-chat-compact")
            Button("Chat Status", systemImage: "info.circle") { open(.status) }
                .accessibilityIdentifier("codex-chat-status")
        }
        .accessibilityIdentifier("codex-workflow-tools")
    }
}

struct CodexWorkflowIndicators: View {
    let session: CodexWorkspaceSession
    let showGoal: () -> Void

    var body: some View {
        if session.collaborationMode == .plan || session.goal != nil {
            HStack(spacing: 12) {
                if session.collaborationMode == .plan {
                    Label("Plan Mode", systemImage: "list.bullet.clipboard")
                        .foregroundStyle(ChatTheme.accent)
                        .accessibilityIdentifier("codex-plan-indicator")
                }
                if let goal = session.goal {
                    Button(action: showGoal) {
                        Label(goal.objective, systemImage: "target")
                            .lineLimit(1)
                            .foregroundStyle(ChatTheme.ink)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Goal, \(goal.status.label), \(goal.objective)")
                    .accessibilityIdentifier("codex-goal-indicator")
                }
                Spacer(minLength: 0)
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.vertical, 6)
            .background(ChatTheme.background)
        }
    }
}

struct CodexChatStatusSheet: View {
    let session: CodexWorkspaceSession
    let workspacePath: String
    let lastReportedUsage: ContextUsage?
    @Environment(\.dismiss) private var dismiss
    @State private var rateLimits: [CodexRateLimit]?
    @State private var rateLimitsUnavailable = false

    private var state: String {
        if !session.ready { return "Disconnected" }
        if session.approvals.contains(where: { !$0.isInput }) { return "Approval requested" }
        if !session.approvals.isEmpty { return "Input requested" }
        return session.working ? "Running" : "Idle"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Session") {
                    LabeledContent("Status", value: state)
                    if let id = session.chat?.id {
                        LabeledContent("Thread") {
                            Text(id).font(.footnote.monospaced()).textSelection(.enabled)
                        }
                    }
                    LabeledContent("Workspace") { Text(workspacePath).textSelection(.enabled) }
                        .accessibilityLabel("Workspace")
                        .accessibilityValue(workspacePath)
                        .accessibilityIdentifier("codex-status-workspace")
                    if let model = session.configOptions.first(where: { $0.category == .model }) {
                        LabeledContent("Model", value: currentName(model))
                    }
                    if let effort = session.configOptions.first(where: { $0.category == .thoughtLevel }) {
                        LabeledContent("Reasoning effort", value: currentName(effort))
                    }
                    if let speed = session.configOptions.first(where: { $0.category == .serviceTier }) {
                        LabeledContent("Speed", value: currentName(speed))
                    }
                    if session.planAvailable {
                        LabeledContent("Mode", value: session.collaborationMode == .plan ? "Plan" : "Default")
                    }
                }
                Section("Context window") {
                    if let usage = session.context ?? lastReportedUsage {
                        let total = "\(usage.used.formatted()) of \(usage.capacity.formatted())"
                        LabeledContent("Tokens used", value: total)
                            .accessibilityLabel("Tokens used")
                            .accessibilityValue(total)
                            .accessibilityIdentifier("codex-status-context")
                        ProgressView(value: usage.fraction)
                            .accessibilityLabel("Context window used")
                        if session.context == nil { Text("Last reported by Codex").foregroundStyle(.secondary) }
                    } else {
                        Text("Usage unavailable").foregroundStyle(.secondary)
                    }
                }
                Section("Rate limits") {
                    if let rateLimits, !rateLimits.isEmpty {
                        ForEach(rateLimits) { limit in
                            VStack(alignment: .leading, spacing: 5) {
                                let percent = (limit.usedPercent / 100).formatted(.percent.precision(.fractionLength(0))) + " used"
                                LabeledContent(rateLimitName(limit), value: percent)
                                    .accessibilityLabel(rateLimitName(limit))
                                    .accessibilityValue(percent)
                                    .accessibilityIdentifier("codex-status-rate-limit-\(limit.id)")
                                if let reset = limit.resetsAt {
                                    Text("Resets \(reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else if rateLimitsUnavailable || rateLimits != nil {
                        Text("Rate limits unavailable").foregroundStyle(.secondary)
                    } else {
                        ForEach(0..<2, id: \.self) { index in
                            SkeletonListRow(
                                showLeadingIcon: false,
                                showSubtitle: true,
                                showTrailingValue: true,
                                titleWidth: [128, 146][index],
                                subtitleWidth: [116, 102][index],
                                trailingWidth: 58
                            )
                        }
                    }
                }
            }
            .moonpoolList()
            .navigationTitle("Chat Status")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: session.ready) {
            rateLimitsUnavailable = false
            rateLimits = nil
            do { rateLimits = try await session.rateLimits() }
            catch { if !Task.isCancelled { rateLimitsUnavailable = true } }
        }
    }

    private func currentName(_ option: SessionConfigOption) -> String {
        option.choices.first(where: { $0.id == option.currentValue })?.name ?? option.currentValue
    }

    private func rateLimitName(_ limit: CodexRateLimit) -> String {
        guard let minutes = limit.durationMinutes, minutes > 0 else { return limit.name }
        let duration = Duration.seconds(Double(minutes) * 60).formatted(
            .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2)
        )
        return "\(limit.name) · \(duration)"
    }
}

struct CodexChatGoalSheet: View {
    let session: CodexWorkspaceSession
    @Environment(\.dismiss) private var dismiss
    @State private var objective = ""
    @State private var confirmClear = false
    @State private var changing = false

    private var trimmedObjective: String { objective.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if let goal = session.goal {
                    Section("Objective") {
                        Text(goal.objective).textSelection(.enabled)
                        LabeledContent("Status", value: goal.status.label)
                        if let used = goal.tokensUsed {
                            LabeledContent("Tokens used", value: goal.tokenBudget.map {
                                "\(used.formatted()) of \($0.formatted())"
                            } ?? used.formatted())
                        }
                        if let elapsed = goal.timeUsed {
                            LabeledContent("Time spent", value: elapsed.formatted(
                                .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)
                            ))
                        }
                    }
                    Section {
                        if goal.status == .active {
                            Button("Pause Goal") { change(.pause) }
                        } else if goal.status.canResume {
                            Button("Resume Goal") { change(.resume) }
                        }
                        Button("Clear Goal", role: .destructive) { confirmClear = true }
                    }
                    .disabled(!session.canManageWorkflow || changing)
                } else if session.goalsAvailable {
                    Section("Objective") {
                        TextField("What should Codex accomplish?", text: $objective, axis: .vertical)
                            .lineLimit(3...6)
                            .accessibilityIdentifier("codex-goal-objective")
                    }
                    Button("Start Goal") { change(.create(trimmedObjective)) }
                        .disabled(trimmedObjective.isEmpty || trimmedObjective.unicodeScalars.count > 4_000
                                  || !session.canManageWorkflow || changing)
                        .accessibilityIdentifier("codex-start-goal")
                } else {
                    Text("Goals are unavailable in this chat.").foregroundStyle(.secondary)
                }
                if let error = session.workflowIssue { Text(error).foregroundStyle(.secondary) }
            }
            .moonpoolList()
            .navigationTitle("Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(changing) } }
            .confirmationDialog("Clear this goal?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear Goal", role: .destructive) { change(.clear) }
            }
        }
        .interactiveDismissDisabled(changing)
    }

    private func change(_ action: CodexGoalAction) {
        guard !changing else { return }
        changing = true
        Task {
            if await session.changeGoal(action) { objective = "" }
            changing = false
        }
    }
}

struct CodexChatReviewSheet: View {
    enum Target: String, CaseIterable {
        case workingTree = "Uncommitted Changes"
        case branch = "Base Branch"
        case commit = "Commit"
        case custom = "Custom Instructions"
    }

    let session: CodexWorkspaceSession
    let onStart: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var target: Target = .workingTree
    @State private var branch = ""
    @State private var commit = ""
    @State private var instructions = ""
    @State private var starting = false

    private var reviewTarget: CodexInlineReviewTarget? {
        switch target {
        case .workingTree: .uncommittedChanges
        case .branch: nonempty(branch).map(CodexInlineReviewTarget.baseBranch)
        case .commit: nonempty(commit).map(CodexInlineReviewTarget.commit)
        case .custom: nonempty(instructions).map(CodexInlineReviewTarget.custom)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Changes to review", selection: $target) {
                    ForEach(Target.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
                .accessibilityIdentifier("codex-review-target")
                switch target {
                case .workingTree:
                    EmptyView()
                case .branch:
                    TextField("Base branch", text: $branch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("codex-review-base-branch")
                case .commit:
                    TextField("Commit SHA", text: $commit)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                case .custom:
                    TextField("What should Codex review?", text: $instructions, axis: .vertical).lineLimit(3...6)
                }
                if let error = session.workflowIssue { Text(error).foregroundStyle(.secondary) }
            }
            .moonpoolList()
            .navigationTitle("Review Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(starting) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start Review", action: start)
                        .disabled(reviewTarget == nil || !session.canStartWorkflow || starting)
                        .accessibilityIdentifier("codex-start-review")
                }
            }
        }
        .interactiveDismissDisabled(starting)
    }

    private func nonempty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func start() {
        guard let reviewTarget, !starting else { return }
        starting = true
        Task {
            if await session.startReview(reviewTarget) {
                onStart()
                dismiss()
            }
            starting = false
        }
    }
}

struct CodexTranscriptArtifact: View {
    let artifact: CodexTurnArtifact

    var body: some View {
        if !artifact.text.isEmpty {
            switch artifact.kind {
            case .reviewTarget:
                Label("Review started · \(artifact.text)", systemImage: "checklist")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityIdentifier("codex-review-progress")
            case .plan, .reviewResult:
                let copyableText = artifact.streaming ? "" : AssistantMessageCopyText.copyableText(from: artifact.text)
                VStack(alignment: .leading, spacing: 8) {
                    Label(artifact.kind == .plan ? "Proposed Plan" : "Code Review",
                          systemImage: artifact.kind == .plan ? "list.bullet.clipboard" : "checklist")
                        .font(.subheadline.weight(.semibold))
                    ChatMarkdown(source: artifact.text, streaming: artifact.streaming)
                    if !copyableText.isEmpty {
                        AssistantMessageCopyButton(text: copyableText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .contentPanel()
                .accessibilityIdentifier(artifact.kind == .plan ? "codex-proposed-plan" : "codex-inline-review")
            }
        }
    }
}

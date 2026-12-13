import RiptideCore
import SwiftUI

struct CodexNewChatScreen: View {
    let endpoint: CodexLocalEndpoint
    let workspaceID: String
    let showSideChats: (() -> Void)?

    private enum Location: String, CaseIterable, Identifiable {
        case current = "Current checkout"
        case worktree = "New worktree"
        var id: Self { self }
    }

    @State private var roots: [String]?
    @State private var root: String?
    @State private var location = Location.current
    @State private var branches: [CodexWorktreeBranch] = []
    @State private var branch: CodexWorktreeBranch?
    @State private var rootFailure: String?
    @State private var branchFailure: String?
    @State private var startFailure: String?
    @State private var loadingBranches = false
    @State private var rootsAttempt = 0
    @State private var branchesAttempt = 0
    @State private var requestID = UUID()
    @State private var startingWorktree = false
    @State private var startLocation: CodexChatStartLocation?
    @State private var availableApprovalPolicies: [CodexInitialApprovalPolicy] = []
    @State private var approvalPolicy: CodexInitialApprovalPolicy?
    @State private var started = false

    var body: some View {
        if started {
            CodexSavedChatScreen(endpoint: endpoint, initialChat: nil, workspaceID: workspaceID,
                                 startLocation: startLocation, initialApprovalPolicy: approvalPolicy,
                                 showSideChats: showSideChats)
        } else {
            Form {
                if let roots {
                    if !roots.isEmpty {
                        Section("Project folder") {
                            if roots.count == 1 {
                                LabeledContent("Folder", value: roots[0])
                            } else {
                                Picker("Folder", selection: $root) {
                                    ForEach(roots, id: \.self) { path in
                                        Text(path).tag(Optional(path))
                                    }
                                }
                                .disabled(startingWorktree)
                                .accessibilityIdentifier("codex-run-folder")
                            }
                        }
                        Section("Run in") {
                            Picker("Run in", selection: $location) {
                                ForEach(Location.allCases) { choice in Text(choice.rawValue).tag(choice) }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                            .disabled(startingWorktree)
                            .accessibilityIdentifier("codex-run-location")
                        }
                        if location == .worktree { branchControl }
                    }
                    if !availableApprovalPolicies.isEmpty {
                        Section("Permissions") {
                            Picker("Approval requests", selection: $approvalPolicy) {
                                Text("Host default").tag(nil as CodexInitialApprovalPolicy?)
                                ForEach(availableApprovalPolicies) { policy in
                                    Text(approvalLabel(policy)).tag(Optional(policy))
                                }
                            }
                            .accessibilityIdentifier("codex-run-approval-policy")
                            .disabled(startingWorktree)
                        }
                    }
                    Section {
                        Button {
                            if location == .worktree {
                                startingWorktree = true
                            } else {
                                startLocation = root.map(CodexChatStartLocation.currentCheckout)
                                started = true
                            }
                        } label: {
                            if startingWorktree { ProgressView("Creating worktree…") }
                            else { Text(location == .worktree ? "Create Worktree and Start" : "Start Chat") }
                        }
                        .disabled(startingWorktree || (location == .worktree && (branch == nil || loadingBranches || branchFailure != nil)))
                        .accessibilityIdentifier("codex-run-start")
                        if let startFailure {
                            Text(startFailure).foregroundStyle(.secondary)
                                .accessibilityIdentifier("codex-run-error")
                            Button("Reload Branches") { branchesAttempt += 1 }
                        }
                    }
                } else if let rootFailure {
                    Section {
                        Text(rootFailure).foregroundStyle(.secondary)
                        Button("Retry") { rootsAttempt += 1 }
                    }
                } else {
                    Section {
                        ForEach(0..<2, id: \.self) { index in
                            SkeletonListRow(
                                showLeadingIcon: false,
                                showSubtitle: false,
                                showTrailingValue: true,
                                titleWidth: [108, 128][index],
                                trailingWidth: [92, 76][index]
                            )
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading project folders")
                    .accessibilityIdentifier("codex-new-chat-skeleton")
                    Section {
                        SkeletonListRow(
                            showLeadingIcon: false,
                            showSubtitle: false,
                            titleWidth: 112
                        )
                    }
                }
            }
            .moonpoolList()
            .navigationTitle("New chat")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: rootsAttempt) { await loadRoots() }
            .task { await loadApprovalPolicies() }
            .task(id: BranchLoad(root: root, usesWorktree: location == .worktree, attempt: branchesAttempt)) {
                await loadBranches()
            }
            .task(id: startingWorktree) {
                if startingWorktree { await createWorktree() }
            }
            .onChange(of: root) { resetWorktree() }
            .onChange(of: branch) { resetWorktree() }
            .onChange(of: location) { startFailure = nil }
            .navigationBarBackButtonHidden(startingWorktree)
        }
    }

    private var branchControl: some View {
        Section("Base branch") {
            if loadingBranches {
                SkeletonListRow(
                    showLeadingIcon: false,
                    showSubtitle: false,
                    showTrailingValue: true,
                    titleWidth: 92,
                    trailingWidth: 84
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading branches")
                .accessibilityIdentifier("codex-branches-skeleton")
            } else if let branchFailure {
                Text(branchFailure).foregroundStyle(.secondary)
                Button("Retry") { branchesAttempt += 1 }
            } else if !branches.isEmpty {
                Picker("Base branch", selection: $branch) {
                    ForEach(branches) { item in Text(item.name).tag(Optional(item)) }
                }
                .accessibilityIdentifier("codex-run-branch")
                .disabled(startingWorktree)
            } else {
                Text("No base branches are available.").foregroundStyle(.secondary)
            }
        }
    }

    private func loadRoots() async {
        rootFailure = nil
        let client = endpoint.makeClient()
        do {
            let paths = try await client.projectRunRoots()
            try Task.checkCancellation()
            var seen = Set<String>()
            roots = paths.filter { seen.insert($0).inserted }
            root = roots?.first
        } catch {
            if !Task.isCancelled { rootFailure = error.localizedDescription }
        }
        await client.close()
    }

    private func loadApprovalPolicies() async {
        let client = endpoint.makeClient()
        let allowed = (try? await client.initialApprovalPolicies()) ?? []
        if !Task.isCancelled { availableApprovalPolicies = allowed }
        await client.close()
    }

    private func approvalLabel(_ policy: CodexInitialApprovalPolicy) -> String {
        switch policy {
        case .askAsNeeded: "Ask when needed"
        case .askBeforeUntrusted: "Ask before untrusted actions"
        case .neverRequest: "Never request approval"
        }
    }

    private func loadBranches() async {
        guard location == .worktree, let root else { return }
        loadingBranches = true
        branchFailure = nil
        startFailure = nil
        let oldBranch = branch
        branches = []
        let client = endpoint.makeClient()
        do {
            let available = try await client.worktreeBranches(in: root)
            try Task.checkCancellation()
            branches = available
            branch = available.first { $0.reference == oldBranch?.reference } ?? available.first
        } catch {
            if !Task.isCancelled { branchFailure = error.localizedDescription }
        }
        if !Task.isCancelled { loadingBranches = false }
        await client.close()
    }

    private func createWorktree() async {
        defer { startingWorktree = false }
        guard let root, let branch else { return }
        startFailure = nil
        let client = endpoint.makeClient()
        do {
            let worktree = try await client.prepareWorktree(in: root, from: branch, requestID: requestID)
            try Task.checkCancellation()
            startLocation = .worktree(worktree)
            started = true
        } catch {
            if !Task.isCancelled { startFailure = error.localizedDescription }
        }
        await client.close()
    }

    private func resetWorktree() {
        requestID = UUID()
        startFailure = nil
    }

    private struct BranchLoad: Hashable {
        let root: String?
        let usesWorktree: Bool
        let attempt: Int
    }
}

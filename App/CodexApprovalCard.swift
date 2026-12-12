import RiptideCore
import SwiftUI

struct CodexApprovalCard: View {
    let approval: CodexChatApproval
    let responding: Bool
    let authenticationIssue: String?
    let submit: (CodexChatApproval, CodexApprovalDecision) -> Void
    @AppStorage(CodexApprovalAuthentication.preferenceKey) private var requireDeviceAuthentication = false
    @State private var confirmSession = false
    @State private var sessionScope: CodexChatApproval?
    @State private var reviewFiles = false
    @State private var reviewToolArguments = false

    private var title: String {
        switch approval.kind {
        case .command: "Command approval"
        case .network: "Network access approval"
        case .files: "File change approval"
        case .mcpTool: "Tool approval"
        case .permissions: "Additional permissions"
        case .input: "Input requested"
        case .host: "Approval requested"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                RiptideIcon(glyph: .shield, size: 13, weight: 1.7)
                    .foregroundStyle(ChatTheme.attention)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.attention)
            }
            if let command = approval.command { CodePreview(source: command, language: "shell") }
            if let cwd = approval.cwd { Text(verbatim: cwd).font(.caption).foregroundStyle(ChatTheme.muted) }
            if let network = approval.network {
                LabeledContent("Host") { Text(verbatim: network.host).textSelection(.enabled) }
                    .font(.footnote.monospaced())
                    .accessibilityLabel("Host")
                    .accessibilityValue(network.host)
                    .accessibilityIdentifier("codex-approval-network-host")
                LabeledContent("Protocol", value: network.transport)
                    .font(.footnote)
                    .accessibilityLabel("Protocol")
                    .accessibilityValue(network.transport)
                    .accessibilityIdentifier("codex-approval-network-protocol")
            }
            if let root = approval.grantRoot {
                LabeledContent("Requested write root") { Text(verbatim: root).textSelection(.enabled) }
                    .font(.footnote.monospaced())
            }
            if let files = approval.fileChanges {
                Button("Review changes (\(files.count))") { reviewFiles = true }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("codex-approval-review-files")
            }
            if let tool = approval.mcpTool {
                LabeledContent("Server", value: tool.server)
                if let connector = tool.connector { LabeledContent("Connector", value: connector) }
                LabeledContent("Tool", value: tool.tool)
                    .accessibilityLabel("Tool")
                    .accessibilityValue(tool.tool)
                    .accessibilityIdentifier("codex-approval-tool-name")
                if let environment = tool.environment { LabeledContent("Environment", value: environment) }
                if tool.arguments != nil {
                    Button("Review tool arguments") { reviewToolArguments = true }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("codex-approval-tool-arguments")
                }
            }
            if let permission = approval.permissionScope {
                if let environment = permission.environment { LabeledContent("Environment", value: environment) }
                if permission.network { Text("Network access to any host").font(.footnote) }
                ForEach(permission.paths, id: \.self) { path in
                    LabeledContent(path.access == .read ? "Read" : "Write") {
                        Text(verbatim: path.path).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                    .accessibilityLabel(path.access == .read ? "Read" : "Write")
                    .accessibilityValue(path.path)
                    .accessibilityIdentifier("codex-approval-permission-\(path.access.rawValue)")
                }
            }
            if let reason = approval.reason { Text(verbatim: reason).font(.subheadline).foregroundStyle(ChatTheme.ink) }
            if !approval.canAllow && !approval.decisions.contains(.acceptForSession) {
                Text(approval.isInput ? "Answer this request in Codex on the host." : "Review this action in Codex on the host.")
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.muted)
            }
            if requireDeviceAuthentication, approval.decisions.contains(where: \.grantsAccess) {
                Label("Authenticate to grant access", systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .accessibilityIdentifier("codex-approval-authentication-required")
            }
            if requireDeviceAuthentication, let authenticationIssue {
                Text(authenticationIssue)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.attention)
                    .accessibilityIdentifier("codex-approval-authentication-issue")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .padding(.top, 2)
            .disabled(responding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.attention.opacity(0.24), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .onDisappear { CodexApprovalAuthentication.shared.cancel(approval.id) }
        .alert("Allow for this chat?", isPresented: $confirmSession, presenting: sessionScope) { scope in
            Button("Confirm chat access") { submit(scope, .acceptForSession) }
            Button("Keep asking", role: .cancel) {}
        } message: { scope in
            switch scope.kind {
            case .network: Text("Codex may access this host again during this chat.")
            case .files: Text("Codex may edit these files again during this chat.")
            case .mcpTool: Text("Codex may run this tool with different arguments during this chat.")
            case .permissions: Text("Codex may use the listed permissions during later turns in this chat.")
            default: Text("Codex may run this command again during this chat.")
            }
        }
        .sheet(isPresented: $reviewFiles) {
            if let files = approval.fileChanges {
                CodexApprovalFileChanges(files: files)
            }
        }
        .sheet(isPresented: $reviewToolArguments) {
            if let arguments = approval.mcpTool?.arguments {
                CodexApprovalToolArguments(arguments: arguments)
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        ForEach(approval.decisions, id: \.self) { decision in
            let isPrimary = decision == .accept
            Button {
                if decision == .acceptForSession {
                    sessionScope = approval
                    confirmSession = true
                } else {
                    submit(approval, decision)
                }
            } label: {
                Text(label(for: decision))
                    .font(.subheadline.weight(isPrimary ? .semibold : .medium))
                    .foregroundStyle(isPrimary ? ChatTheme.background : (decision == .cancel ? ChatTheme.warning : ChatTheme.ink))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 40)
                    .background(isPrimary ? ChatTheme.sidebarAccent : ChatTheme.raised, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(decision.grantsAccess && CodexApprovalAuthentication.shared.requestID != nil)
            .accessibilityIdentifier("codex-approval-\(decision.rawValue)")
        }
    }

    private func label(for decision: CodexApprovalDecision) -> String {
        switch decision {
        case .accept: approval.kind == .permissions ? "Allow for this turn" : "Allow once"
        case .acceptForSession: "Allow for this chat"
        case .decline: "Decline"
        case .cancel: "Cancel request"
        }
    }
}

private struct CodexApprovalFileChanges: View {
    @Environment(\.dismiss) private var dismiss
    let files: [CodexChatApproval.FileChange]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(file.operation.rawValue.capitalized).font(.caption.weight(.semibold))
                            Text(verbatim: file.path).font(.footnote.monospaced()).textSelection(.enabled)
                            if let destination = file.destination {
                                LabeledContent("Move to") { Text(verbatim: destination).textSelection(.enabled) }
                                    .font(.footnote.monospaced())
                            }
                            CodePreview(source: file.diff, language: file.operation == .update ? "diff" : "text")
                        }
                    }
                }
                .padding()
            }
            .moonpoolList()
            .navigationTitle("Proposed file changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct CodexApprovalToolArguments: View {
    @Environment(\.dismiss) private var dismiss
    let arguments: String

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(verbatim: arguments).font(.footnote.monospaced()).textSelection(.enabled).padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .moonpoolList()
            .navigationTitle("Tool arguments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

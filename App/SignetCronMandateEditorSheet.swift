import RiptideCore
import SwiftUI

/// Native obsidian editor sheet for creating, updating, or revoking an Owner-Sealed Standing Cron Mandate.
struct SignetCronMandateEditorSheet: View {
    let model: AgentChatModel
    let agents: [SignetAgentRecord]
    let overview: SignetOverview?
    let fixedAgentID: String?
    let existingMandate: SignetCronMandateRecord?
    let onSaved: (SignetCronMandateRecord) -> Void
    var onDeleted: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var selectedAgentID: String
    @State private var jobID: String
    @State private var name: String
    @State private var allowedTools: [String]
    @State private var newToolInput = ""
    @State private var maxWritesPerRun: Int
    @State private var instruction: String
    @State private var enabled: Bool
    @State private var expiresAt: Int?
    @State private var saving = false
    @State private var confirmingDelete = false
    @State private var errorMessage: String?

    init(
        model: AgentChatModel,
        agents: [SignetAgentRecord],
        overview: SignetOverview? = nil,
        fixedAgentID: String? = nil,
        existingMandate: SignetCronMandateRecord? = nil,
        initialJobID: String = "",
        initialName: String = "",
        initialAllowedTools: [String] = [],
        initialMaxWritesPerRun: Int = 25,
        initialInstruction: String = "",
        initialExpiresAt: Int? = nil,
        onSaved: @escaping (SignetCronMandateRecord) -> Void,
        onDeleted: ((String) -> Void)? = nil
    ) {
        self.model = model
        self.agents = agents
        self.overview = overview
        self.fixedAgentID = fixedAgentID
        self.existingMandate = existingMandate
        self.onSaved = onSaved
        self.onDeleted = onDeleted

        let defaultAgent = fixedAgentID
            ?? existingMandate?.agentID
            ?? agents.first(where: { !$0.revoked })?.id
            ?? agents.first?.id
            ?? ""
        _selectedAgentID = State(initialValue: defaultAgent)
        _jobID = State(initialValue: existingMandate?.jobID ?? initialJobID)
        _name = State(initialValue: existingMandate?.name ?? initialName)
        _allowedTools = State(initialValue: existingMandate?.allowedTools ?? initialAllowedTools)
        _maxWritesPerRun = State(initialValue: existingMandate?.maxWritesPerRun ?? initialMaxWritesPerRun)
        _instruction = State(initialValue: existingMandate?.instruction ?? initialInstruction)
        _enabled = State(initialValue: existingMandate?.enabled ?? true)
        _expiresAt = State(initialValue: SignetCronMandateRecord.resolvedExpiresAt(
            existing: existingMandate,
            override: initialExpiresAt
        ))
    }

    private var canSubmit: Bool {
        !saving
            && !selectedAgentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !jobID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !allowedTools.isEmpty
            && !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.warning)
                            .listRowBackground(ChatTheme.surface)
                    }
                }

                Section {
                    if fixedAgentID == nil && agents.count > 1 {
                        Picker("Agent", selection: $selectedAgentID) {
                            ForEach(agents) { agent in
                                Text(agent.name).tag(agent.id)
                            }
                        }
                        .tint(ChatTheme.sidebarAccent)
                        .listRowBackground(ChatTheme.surface)
                    } else {
                        HStack {
                            Text("Agent")
                                .foregroundStyle(ChatTheme.muted)
                            Spacer()
                            Text(agents.first(where: { $0.id == selectedAgentID })?.name ?? selectedAgentID)
                                .foregroundStyle(ChatTheme.ink)
                        }
                        .listRowBackground(ChatTheme.surface)
                    }

                    HStack {
                        Text("Job name")
                            .foregroundStyle(ChatTheme.muted)
                        TextField("Weekly reconciliation", text: $name)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(ChatTheme.ink)
                            .accessibilityIdentifier("cron-mandate-editor-name")
                    }
                    .listRowBackground(ChatTheme.surface)

                    HStack {
                        Text("Job ID")
                            .foregroundStyle(ChatTheme.muted)
                        TextField("job_id", text: $jobID)
                            .multilineTextAlignment(.trailing)
                            .font(.subheadline.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(ChatTheme.ink)
                            .disabled(existingMandate != nil)
                            .accessibilityIdentifier("cron-mandate-editor-job-id")
                    }
                    .listRowBackground(ChatTheme.surface)
                } header: {
                    Text("Scheduled Job")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                }

                Section {
                    if !allowedTools.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(allowedTools, id: \.self) { tool in
                                let desc = SignetToolLabeler.describe(tool)
                                HStack(spacing: 10) {
                                    Image(systemName: SignetConnectCard.symbolName(for: desc.integrationID))
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(ChatTheme.sidebarAccent)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(desc.displayTitle)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(ChatTheme.ink)
                                        Text(tool)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(ChatTheme.muted)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    Button {
                                        allowedTools.removeAll { $0 == tool }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(ChatTheme.muted)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove \(desc.displayTitle)")
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .listRowBackground(ChatTheme.surface)
                    }

                    HStack(spacing: 8) {
                        TextField("service/account:tool_name", text: $newToolInput)
                            .font(.subheadline.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(ChatTheme.ink)
                            .onSubmit { addToolFromInput() }
                            .accessibilityIdentifier("cron-mandate-editor-add-tool-input")
                        Button("Add") {
                            addToolFromInput()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .disabled(newToolInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("cron-mandate-editor-add-tool-button")
                    }
                    .listRowBackground(ChatTheme.surface)
                } header: {
                    Text("Allowed Write Tools")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                } footer: {
                    Text("Destructive and hard-confirm tools stay blocked even if listed here.")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                }

                Section {
                    Stepper(value: $maxWritesPerRun, in: 1...500, step: maxWritesPerRun >= 25 ? 5 : 1) {
                        HStack {
                            Text("Max writes per run")
                                .foregroundStyle(ChatTheme.ink)
                            Spacer()
                            Text("\(maxWritesPerRun)")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                        }
                    }
                    .listRowBackground(ChatTheme.surface)

                    Toggle("Enabled", isOn: $enabled)
                        .tint(ChatTheme.sidebarAccent)
                        .listRowBackground(ChatTheme.surface)

                    if let expiresAt, expiresAt > 0 {
                        let expDate = Date(timeIntervalSince1970: TimeInterval(expiresAt))
                        HStack {
                            Text("Expires")
                                .foregroundStyle(ChatTheme.ink)
                            Spacer()
                            Text(expDate.formatted(date: .abbreviated, time: .shortened))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(ChatTheme.muted)
                        }
                        .listRowBackground(ChatTheme.surface)
                    }
                } header: {
                    Text("Limits")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                }

                Section {
                    TextEditor(text: $instruction)
                        .frame(minHeight: 110)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.ink)
                        .scrollContentBackground(.hidden)
                        .accessibilityIdentifier("cron-mandate-editor-instruction")
                        .listRowBackground(ChatTheme.surface)
                } header: {
                    Text("Standing Instruction")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                } footer: {
                    Text("The Alignment Judge evaluates every unattended write strictly against this sealed text.")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                }

                if let existingMandate {
                    Section {
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Text("Revoke Mandate")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 40)
                        }
                        .disabled(saving)
                        .listRowBackground(ChatTheme.surface)
                        .accessibilityIdentifier("cron-mandate-editor-revoke-\(existingMandate.id)")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(ChatTheme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(ChatTheme.border)
                        .frame(height: 0.5)
                    Button {
                        Task { await saveMandate() }
                    } label: {
                        HStack(spacing: 8) {
                            if saving {
                                ProgressView()
                                    .tint(ChatTheme.background)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: SignetOwnerSigning.authSymbol)
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(saving ? "Sealing…" : (existingMandate == nil ? "Seal with Face ID" : "Update Seal with Face ID"))
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(ChatTheme.background)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 48)
                        .background(canSubmit ? ChatTheme.sidebarAccent : ChatTheme.muted.opacity(0.35), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("cron-mandate-editor-save")
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                }
                .background(ChatTheme.background.ignoresSafeArea(edges: .bottom))
            }
            .navigationTitle(existingMandate == nil ? "Seal Cron Mandate" : "Edit Cron Mandate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                }
            }
            .confirmationDialog(
                "Revoke mandate for \"\(name.isEmpty ? jobID : name)\"?",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Revoke with Face ID", role: .destructive) {
                    Task { await deleteMandate() }
                }
            } message: {
                Text("Unattended writes for this scheduled job will be blocked immediately.")
            }
        }
        .moonpoolColorScheme()
        .accessibilityIdentifier("cron-mandate-editor-sheet")
    }

    private func addToolFromInput() {
        let pieces = newToolInput
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !pieces.isEmpty else { return }
        for piece in pieces {
            if SignetCronMandateBlock.isOverbroadWildcard(piece) {
                errorMessage = "Catch-all wildcard '\(piece)' is not allowed. Specify concrete tools."
                return
            }
            if !allowedTools.contains(piece) {
                allowedTools.append(piece)
            }
        }
        newToolInput = ""
        errorMessage = nil
    }

    private func saveMandate() async {
        addToolFromInput()
        guard canSubmit else { return }
        saving = true
        errorMessage = nil
        defer { saving = false }
        let cleanJobID = jobID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanInstr = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let saved = try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Seal cron mandate '\(cleanName.isEmpty ? cleanJobID : cleanName)'"
            ) { challengeID, sigHex in
                try await model.upsertSignetCronMandate(
                    agentID: selectedAgentID,
                    jobID: cleanJobID,
                    name: cleanName.isEmpty ? cleanJobID : cleanName,
                    instruction: cleanInstr,
                    allowedTools: allowedTools,
                    maxWritesPerRun: maxWritesPerRun,
                    expiresAt: expiresAt,
                    enabled: enabled,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            onSaved(saved)
            dismiss()
        } catch SignetOwnerSigning.SigningError.cancelled {
            // User dismissed Face ID cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteMandate() async {
        guard let existingMandate else { return }
        saving = true
        errorMessage = nil
        defer { saving = false }
        do {
            try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Revoke cron mandate '\(existingMandate.name)'"
            ) { challengeID, sigHex in
                try await model.deleteSignetCronMandate(
                    mandateID: existingMandate.id,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            onDeleted?(existingMandate.id)
            dismiss()
        } catch SignetOwnerSigning.SigningError.cancelled {
            // User dismissed Face ID cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

import RiptideCore
import SwiftUI

/// Inline Face ID-backed Agent Signet Cron Mandate card rendered for structured
/// ```` ```signet-cron-mandate ```` blocks proposed by agents via `present_cron_mandate`.
///
/// Security invariant: Live mandate state is always fetched out-of-band from Agent Signet.
/// Sealing requires hardware Face ID / Passkey confirmation of the exact tools, write cap,
/// and standing instruction shown on this card.
struct SignetCronMandateCard: View {
    let block: SignetCronMandateBlock
    let model: AgentChatModel
    var onSealed: ((SignetCronMandateRecord) -> Void)? = nil

    @State private var overview: SignetOverview?
    @State private var sealedRecord: SignetCronMandateRecord?
    @State private var dismissed = false
    @State private var loading = true
    @State private var sealing = false
    @State private var revoking = false
    @State private var instructionExpanded = false
    @State private var rawToolsExpanded = false
    @State private var showingEditor = false
    @State private var errorMessage: String?

    private var resolvedAgentID: String {
        if let ov = overview,
           let resolved = ov.resolveAgentID(
               preferred: block.agentID,
               workspaceAgentName: model.target.name,
               workspaceAgentID: model.target.id
           ) {
            return resolved
        }
        return block.agentID ?? model.target.id
    }

    private var liveMandate: SignetCronMandateRecord? {
        if let sealedRecord { return sealedRecord }
        return overview?.cronMandate(forJobID: block.jobID, agentID: resolvedAgentID)
    }

    private var isAlreadySealedAndCurrent: Bool {
        if let live = liveMandate {
            return live.isActiveAndValid && (sealedRecord != nil || live.coversProposal(block))
        }
        return false
    }

    private var isUpdatingExisting: Bool {
        guard let live = liveMandate, live.isActiveAndValid else { return false }
        return !isAlreadySealedAndCurrent
    }

    private var activeTools: [String] {
        if isAlreadySealedAndCurrent, let live = liveMandate {
            return live.allowedTools
        }
        return block.allowedTools
    }

    private var activeInstruction: String {
        if isAlreadySealedAndCurrent, let live = liveMandate {
            return live.instruction
        }
        return block.instruction
    }

    private var activeMaxWrites: Int {
        if isAlreadySealedAndCurrent, let live = liveMandate {
            return live.maxWritesPerRun
        }
        return block.maxWritesPerRun
    }

    private var accentColor: Color {
        if dismissed { return ChatTheme.muted }
        return isAlreadySealedAndCurrent ? ChatTheme.sidebarAccent : ChatTheme.attention
    }

    private var statusBadgeText: String {
        if dismissed { return "Dismissed" }
        if isAlreadySealedAndCurrent { return "Sealed" }
        if isUpdatingExisting { return "Update" }
        return "Needs Seal"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            headerRow

            if let reason = block.reason, !reason.isEmpty, !isAlreadySealedAndCurrent, !dismissed {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            toolsSection

            instructionSection

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cron-mandate-error-\(block.jobID)")
            }

            actionArea
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(ChatTheme.surface.opacity(0.96))
            shape.fill(
                RadialGradient(
                    colors: [accentColor.opacity(0.11), .clear],
                    center: .topLeading,
                    startRadius: 0,
                    endRadius: 210
                )
            )
            shape.strokeBorder(accentColor.opacity(dismissed ? 0.25 : 0.34), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("signet-cron-mandate-card-\(block.jobID)")
        .task(id: block.id) {
            await loadOverview()
        }
        .sheet(isPresented: $showingEditor) {
            SignetCronMandateEditorSheet(
                model: model,
                agents: overview?.agents ?? [],
                overview: overview,
                fixedAgentID: resolvedAgentID,
                existingMandate: isAlreadySealedAndCurrent ? liveMandate : nil,
                initialJobID: block.jobID,
                initialName: block.name,
                initialAllowedTools: activeTools,
                initialMaxWritesPerRun: activeMaxWrites,
                initialInstruction: activeInstruction,
                initialExpiresAt: SignetCronMandateRecord.resolvedExpiresAt(existing: liveMandate),
                onSaved: { saved in
                    sealedRecord = saved
                    dismissed = false
                    errorMessage = nil
                    onSealed?(saved)
                    Task { await loadOverview() }
                },
                onDeleted: { _ in
                    sealedRecord = nil
                    Task { await loadOverview() }
                }
            )
        }
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isAlreadySealedAndCurrent ? "checkmark.shield.fill" : "lock.shield")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accentColor)
                    .accessibilityHidden(true)

                Text(block.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(2)

                Spacer(minLength: 8)

                Text(statusBadgeText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(accentColor.opacity(0.13), in: Capsule(style: .continuous))
                    .accessibilityIdentifier("cron-mandate-status-\(block.jobID)")
            }

            HStack(spacing: 6) {
                if let schedule = block.schedule, !schedule.isEmpty {
                    Text(schedule)
                    Text("·")
                }
                Text("Max \(activeMaxWrites) writes/run")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(ChatTheme.muted)
        }
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SignetMandateFlowLayout(spacing: 6) {
                ForEach(activeTools, id: \.self) { rawTool in
                    let desc = SignetToolLabeler.describe(rawTool)
                    HStack(spacing: 5) {
                        Image(systemName: SignetConnectCard.symbolName(for: desc.integrationID))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isAlreadySealedAndCurrent ? ChatTheme.sidebarAccent : ChatTheme.ink.opacity(0.75))
                        Text(desc.displayTitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(ChatTheme.background.opacity(0.75))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(
                                isAlreadySealedAndCurrent ? ChatTheme.sidebarAccent.opacity(0.24) : ChatTheme.border,
                                lineWidth: 0.75
                            )
                    )
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    rawToolsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Text(rawToolsExpanded ? "Hide tool IDs" : "Inspect tool IDs")
                    Image(systemName: rawToolsExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
            }
            .buttonStyle(.plain)

            if rawToolsExpanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(activeTools, id: \.self) { rawTool in
                        Text(rawTool)
                            .font(.caption2.monospaced())
                            .foregroundStyle(ChatTheme.muted)
                            .textSelection(.enabled)
                    }
                    Text("job_id: \(block.jobID) · agent: \(resolvedAgentID)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(ChatTheme.muted.opacity(0.8))
                        .padding(.top, 2)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ChatTheme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var instructionSection: some View {
        let isLong = activeInstruction.count > 130 || activeInstruction.contains("\n")
        return HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(accentColor.opacity(0.65))
                .frame(width: 2.5)

            VStack(alignment: .leading, spacing: 4) {
                Text(activeInstruction)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.ink.opacity(0.9))
                    .lineLimit(instructionExpanded ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                if isLong {
                    Button(instructionExpanded ? "Less" : "Full mandate") {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            instructionExpanded.toggle()
                        }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.background.opacity(0.62), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.6)
        )
    }

    @ViewBuilder
    private var actionArea: some View {
        if isAlreadySealedAndCurrent {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    RiptideIcon(glyph: .check, size: 12, weight: 1.8)
                        .foregroundStyle(ChatTheme.sidebarAccent)
                    Text("Sealed · Active")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                }
                .accessibilityIdentifier("cron-mandate-sealed-\(block.jobID)")

                Spacer(minLength: 8)

                Button("Edit") {
                    showingEditor = true
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                .buttonStyle(.plain)
                .accessibilityIdentifier("cron-mandate-edit-\(block.jobID)")

                if let live = liveMandate {
                    Button {
                        Task { await revoke(live) }
                    } label: {
                        Text(revoking ? "…" : "Revoke")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.warning)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(ChatTheme.warning.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(revoking)
                    .accessibilityIdentifier("cron-mandate-revoke-\(block.jobID)")
                }
            }
            .padding(.top, 2)
        } else if dismissed {
            HStack {
                Text("Dismissed — unattended writes stay blocked.")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                Spacer()
                Button("Review") {
                    dismissed = false
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .buttonStyle(.plain)
            }
        } else if loading {
            SignetConnectActionSkeleton()
        } else {
            VStack(spacing: 8) {
                Button {
                    Task { await sealNow() }
                } label: {
                    HStack(spacing: 8) {
                        if sealing {
                            ProgressView()
                                .tint(ChatTheme.background)
                                .controlSize(.small)
                        } else {
                            Image(systemName: SignetOwnerSigning.authSymbol)
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(sealing ? "Sealing…" : (isUpdatingExisting ? "Update Seal with Face ID" : "Seal with Face ID"))
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(ChatTheme.background)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .background(ChatTheme.sidebarAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(sealing)
                .accessibilityIdentifier("cron-mandate-seal-\(block.jobID)")

                HStack(spacing: 8) {
                    Button {
                        showingEditor = true
                    } label: {
                        Text("Edit Scope")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 36)
                            .background(ChatTheme.background.opacity(0.7), in: Capsule())
                            .overlay(Capsule().stroke(ChatTheme.border, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .disabled(sealing)
                    .accessibilityIdentifier("cron-mandate-edit-\(block.jobID)")

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            dismissed = true
                        }
                    } label: {
                        Text("Dismiss")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.muted)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 36)
                            .background(ChatTheme.background.opacity(0.45), in: Capsule())
                            .overlay(Capsule().stroke(ChatTheme.border, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .disabled(sealing)
                    .accessibilityIdentifier("cron-mandate-dismiss-\(block.jobID)")
                }
            }
        }
    }

    private func loadOverview() async {
        loading = true
        defer { loading = false }
        do {
            overview = try await model.readSignetOverview()
            errorMessage = nil
        } catch {
            // Keep card interactive even if overview prefetch fails transiently.
            overview = nil
        }
    }

    private func sealNow() async {
        guard !sealing else { return }
        sealing = true
        errorMessage = nil
        defer { sealing = false }
        do {
            let saved = try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Seal cron mandate '\(block.name)'"
            ) { challengeID, sigHex in
                try await model.upsertSignetCronMandate(
                    agentID: resolvedAgentID,
                    jobID: block.jobID,
                    name: block.name,
                    instruction: block.instruction,
                    allowedTools: block.allowedTools,
                    maxWritesPerRun: block.maxWritesPerRun,
                    expiresAt: SignetCronMandateRecord.resolvedExpiresAt(existing: liveMandate),
                    enabled: true,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            sealedRecord = saved
            overview = try? await model.readSignetOverview()
            onSealed?(saved)
        } catch SignetOwnerSigning.SigningError.cancelled {
            // User cancelled Face ID cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func revoke(_ mandate: SignetCronMandateRecord) async {
        guard !revoking else { return }
        revoking = true
        errorMessage = nil
        defer { revoking = false }
        do {
            try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Revoke cron mandate '\(mandate.name)'"
            ) { challengeID, sigHex in
                try await model.deleteSignetCronMandate(
                    mandateID: mandate.id,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            sealedRecord = nil
            overview = try? await model.readSignetOverview()
        } catch SignetOwnerSigning.SigningError.cancelled {
            // User cancelled Face ID cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct SignetMandateFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            let lineRight = x + size.width
            maxLineWidth = max(maxLineWidth, lineRight)
            x = lineRight + spacing
        }
        return CGSize(width: min(maxWidth, maxLineWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}

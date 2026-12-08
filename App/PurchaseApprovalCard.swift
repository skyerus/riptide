import RiptideCore
import SwiftUI
import UIKit

/// Native Face ID-backed exact-order purchase approval card fetched out-of-band from Agent Signet.
struct PurchaseApprovalCard: View {
    private let request: PermissionRequest?
    private let mandateID: String
    private let fallbackTitle: String
    private let model: AgentChatModel
    private let onApproved: ((PurchaseMandate) -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .caption) private var detailLabelWidth: CGFloat = 82

    @State private var mandate: PurchaseMandate?
    @State private var resolvedStatus: String?
    @State private var screenshotImage: UIImage?
    @State private var expired = false
    @State private var loading = true
    @State private var submitting = false
    @State private var errorMessage: String?
    @State private var showingScreenshot = false
    @State private var retryCount = 0
    @State private var loadedRetryCount = -1

    init(request: PermissionRequest, invitation: PurchaseApprovalInvitation, model: AgentChatModel) {
        self.request = request
        self.mandateID = invitation.mandateID
        self.fallbackTitle = request.title
        self.model = model
        self.onApproved = nil
    }

    init(mandateID: String, model: AgentChatModel, onApproved: ((PurchaseMandate) -> Void)? = nil) {
        self.request = nil
        self.mandateID = mandateID
        self.fallbackTitle = "Verifying checkout…"
        self.model = model
        self.onApproved = onApproved
    }

    private var isInline: Bool { request == nil }

    private var loadTaskID: String {
        "\(mandateID)-\(scenePhase == .active)-\(model.connectionPhase.isConnected)-\(model.connectionPhase.isOffline)-\(retryCount)"
    }

    private func effectiveStatus(for mandate: PurchaseMandate) -> String {
        resolvedStatus ?? mandate.status
    }

    private var showsActions: Bool {
        if !isInline { return true }
        if loading { return false }
        guard let mandate else { return true }
        return effectiveStatus(for: mandate) == "pending" && !expired && !mandate.isExpired()
    }

    private var accentBorderColor: Color {
        guard let mandate else { return ChatTheme.attention.opacity(0.4) }
        switch effectiveStatus(for: mandate) {
        case "approved", "consumed":
            return ChatTheme.sidebarAccent.opacity(0.45)
        case "declined", "expired":
            return ChatTheme.border
        default:
            return expired ? ChatTheme.border : ChatTheme.attention.opacity(0.4)
        }
    }

    private var headerIconName: String {
        guard let mandate else { return "checkmark.shield" }
        switch effectiveStatus(for: mandate) {
        case "approved", "consumed":
            return "checkmark.shield.fill"
        case "declined":
            return "xmark.shield"
        default:
            return "checkmark.shield"
        }
    }

    private var headerIconColor: Color {
        guard let mandate else { return ChatTheme.attention }
        switch effectiveStatus(for: mandate) {
        case "approved", "consumed":
            return ChatTheme.sidebarAccent
        case "declined", "expired":
            return ChatTheme.muted
        default:
            return expired ? ChatTheme.muted : ChatTheme.attention
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            header

            if loading {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChatTheme.sidebarAccent)
                    Text("Loading verified order…")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                }
                .padding(.vertical, 6)
            } else if let mandate {
                orderDetails(mandate)
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("purchase-approval-error")
            }

            if showsActions {
                actions
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape.strokeBorder(accentBorderColor, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .disabled(request != nil && model.selected.stopping)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("purchase-approval-card")
        .task(id: loadTaskID) {
            await loadMandate()
        }
        .task(id: mandate?.expiresAt) {
            guard let mandate, effectiveStatus(for: mandate) == "pending" else { return }
            let remaining = mandate.expiresAt.timeIntervalSinceNow
            if remaining <= 0 {
                expired = true
                return
            }
            try? await Task.sleep(for: .seconds(remaining))
            if !Task.isCancelled, effectiveStatus(for: mandate) == "pending" {
                expired = true
            }
        }
        .sheet(isPresented: $showingScreenshot) {
            if let image = screenshotImage {
                PurchaseScreenshotPreviewSheet(
                    image: image,
                    merchant: mandate?.merchant ?? "Checkout",
                    origin: mandate?.groundedOrigin ?? ""
                )
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        let verificationBadge = mandate.map { mandate in
            Text("#\(mandate.verificationCode)")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(ChatTheme.muted)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(ChatTheme.raised, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(ChatTheme.border.opacity(0.7), lineWidth: 0.5)
                }
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Verification code \(mandate.verificationCode)")
                .accessibilityIdentifier("purchase-approval-code")
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: headerIconName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(headerIconColor)
                    .frame(width: 40, height: 40)
                    .background(headerIconColor.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Purchase approval")
                        .font(.headline)
                        .foregroundStyle(ChatTheme.ink)
                    if let mandate {
                        Text(mandate.merchant)
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                    } else {
                        Text(fallbackTitle)
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(2)
                    }
                }

                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 6)
                    verificationBadge
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                verificationBadge
            }
        }
    }

    @ViewBuilder
    private func orderDetails(_ mandate: PurchaseMandate) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let image = screenshotImage {
                let previewShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                Button {
                    showingScreenshot = true
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, minHeight: 152, maxHeight: 152, alignment: .top)
                            .clipped()
                            .clipShape(previewShape)
                            .overlay {
                                previewShape
                                    .strokeBorder(ChatTheme.border, lineWidth: 0.75)
                            }

                        Label("Inspect checkout", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.76), in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                            }
                            .padding(8)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Inspect checkout screenshot")
                .accessibilityIdentifier("purchase-approval-inspect-checkout")
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(mandate.items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(item.quantity)×")
                            .font(.footnote.monospacedDigit().weight(.semibold))
                            .foregroundStyle(ChatTheme.muted)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ChatTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            if let variant = item.variant, !variant.isEmpty {
                                Text(variant)
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                            }
                        }
                        Spacer(minLength: 8)
                        if let price = item.unitPrice, !price.isEmpty {
                            Text(price)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(12)
            .background(ChatTheme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ChatTheme.border.opacity(0.6), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            VStack(alignment: .leading, spacing: 7) {
                if !mandate.groundedOrigin.isEmpty {
                    detailRow(label: "Verified site", value: mandate.groundedOrigin, monospaced: true)
                }
                if !mandate.shippingAddress.isEmpty {
                    detailRow(label: "Ship to", value: mandate.shippingAddress)
                }
                if !mandate.paymentMethod.isEmpty {
                    detailRow(label: "Payment", value: mandate.paymentMethod)
                }
                Divider().overlay(ChatTheme.border)
                HStack(alignment: .firstTextBaseline) {
                    Text("Exact total")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                    Spacer()
                    Text(mandate.totalDisplay)
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle(ChatTheme.ink)
                        .accessibilityIdentifier("purchase-approval-total")
                }
            }

            statusFooter(mandate)
        }
    }

    @ViewBuilder
    private func statusFooter(_ mandate: PurchaseMandate) -> some View {
        let status = effectiveStatus(for: mandate)
        switch status {
        case "consumed":
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.sidebarAccent)
                Text("Approved and submitted to checkout")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("purchase-approval-status")
        case "approved":
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.sidebarAccent)
                Text("Approved · completing order…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("purchase-approval-status")
        case "declined":
            HStack(spacing: 6) {
                Image(systemName: "xmark.circle")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                Text("Purchase declined")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("purchase-approval-status")
        default:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = mandate.remainingSeconds(now: context.date)
                let isActive = remaining > 0 && !expired && status == "pending"
                HStack(spacing: 6) {
                    Image(systemName: isActive ? "lock.fill" : "clock.badge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(isActive ? ChatTheme.sidebarAccent : ChatTheme.warning)
                    Text(isActive
                         ? "Bound to this exact checkout page · expires in \(remaining)s"
                         : "This approval request has expired.")
                        .font(.caption)
                        .foregroundStyle(isActive ? ChatTheme.muted : ChatTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func detailRow(label: String, value: String, monospaced: Bool = false) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                Text(value)
                    .font(monospaced ? .caption.monospaced() : .caption)
                    .foregroundStyle(ChatTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .frame(width: min(detailLabelWidth, 120), alignment: .leading)
                Text(value)
                    .font(monospaced ? .caption.monospaced() : .caption)
                    .foregroundStyle(ChatTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var actions: some View {
        if isInline && mandate == nil {
            primaryActionButton
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    declineButton
                    Spacer(minLength: 6)
                    primaryActionButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    primaryActionButton
                    declineButton
                }
            }
        }
    }

    private var declineButton: some View {
        Button("Decline", role: .cancel) {
            decline()
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(ChatTheme.muted)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .buttonStyle(.plain)
        .disabled(submitting)
        .accessibilityIdentifier("purchase-approval-decline")
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        if mandate == nil && !loading {
            Button("Retry") {
                if !model.connectionPhase.isConnected {
                    Task { await model.reconnectNow() }
                }
                retryCount += 1
            }
            .buttonStyle(.bordered)
            .tint(ChatTheme.ink)
            .frame(minHeight: 44)
            .disabled(submitting)
        } else if let mandate {
            let isUnavailable = expired || mandate.isExpired() || effectiveStatus(for: mandate) != "pending"
            Button {
                approve(mandate)
            } label: {
                HStack(spacing: 7) {
                    if submitting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(ChatTheme.background)
                    } else {
                        Image(systemName: PurchaseApprovalSigning.authSymbol)
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(submitting ? "Approving…" : "Approve \(mandate.totalDisplay)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                }
                .foregroundStyle(ChatTheme.background)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(
                    isUnavailable ? ChatTheme.muted.opacity(0.45) : ChatTheme.sidebarAccent,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(submitting || isUnavailable)
            .accessibilityIdentifier("purchase-approval-approve")
        }
    }

    private func loadMandate() async {
        guard scenePhase == .active else { return }
        if mandate != nil && loadedRetryCount == retryCount {
            return
        }
        guard model.connectionPhase.isConnected else {
            if model.connectionPhase.isOffline {
                loading = false
                errorMessage = "Connect to load verified order details."
            } else {
                loading = true
                errorMessage = nil
            }
            return
        }
        loading = true
        errorMessage = nil
        do {
            let loaded = try await model.readPurchaseMandate(mandateID)
            mandate = loaded
            resolvedStatus = nil
            loadedRetryCount = retryCount
            expired = loaded.isExpired()
            screenshotImage = loaded.screenshotData.flatMap(UIImage.init(data:))
            if request != nil && loaded.status != "pending" {
                errorMessage = "This approval is \(loaded.status)."
            }
        } catch {
            mandate = nil
            screenshotImage = nil
            expired = false
            errorMessage = error.localizedDescription
        }
        loading = false
    }

    private func approve(_ mandate: PurchaseMandate) {
        guard !submitting else { return }
        if expired || mandate.isExpired() {
            expired = true
            errorMessage = PurchaseApprovalError.expired.localizedDescription
            return
        }
        submitting = true
        errorMessage = nil
        Task {
            defer { submitting = false }
            do {
                let proof = try await PurchaseApprovalSigning.sign(mandate)
                if let request {
                    _ = try await model.approvePurchase(
                        request,
                        mandate: mandate,
                        signatureBase64: proof.signatureBase64,
                        publicKeyBase64: proof.publicKeyBase64,
                        deviceID: proof.deviceID,
                        authMethod: proof.authMethod
                    )
                } else {
                    let result = try await model.approveInlinePurchase(
                        mandate: mandate,
                        signatureBase64: proof.signatureBase64,
                        publicKeyBase64: proof.publicKeyBase64,
                        deviceID: proof.deviceID,
                        authMethod: proof.authMethod
                    )
                    resolvedStatus = result.status
                    onApproved?(mandate)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func decline() {
        guard !submitting else { return }
        submitting = true
        errorMessage = nil
        Task {
            defer { submitting = false }
            if let request {
                await model.declinePurchase(request)
            } else {
                do {
                    let result = try await model.declineInlinePurchase(mandateID)
                    resolvedStatus = result.status
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct PurchaseScreenshotPreviewSheet: View {
    let image: UIImage
    let merchant: String
    let origin: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(ChatTheme.border, lineWidth: 0.75)
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .background(ChatTheme.background)
            .navigationTitle(merchant)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !origin.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(ChatTheme.sidebarAccent)
                        Text(origin)
                            .font(.caption.monospaced())
                            .foregroundStyle(ChatTheme.muted)
                    }
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(ChatTheme.surface)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(ChatTheme.border)
                            .frame(height: 0.5)
                    }
                }
            }
        }
    }
}

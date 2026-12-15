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
    @State private var showingOrderDetails = false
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
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 16) {
            header

            if loading {
                PurchaseApprovalSkeleton()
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
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape.strokeBorder(accentBorderColor.opacity(0.65), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .disabled(request != nil && model.selected.stopping)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("purchase-approval-card")
        .task(id: loadTaskID) {
            await loadMandate()
        }
        .onChange(of: model.selected.working) { wasWorking, isWorking in
            guard isInline, wasWorking, !isWorking,
                  let currentMandate = mandate,
                  effectiveStatus(for: currentMandate) == "approved" else { return }
            Task { await refreshMandateStatusSilently() }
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
        HStack(alignment: .center, spacing: 8) {
            RiptideIcon(glyph: .shield, size: 14, weight: 1.7)
                .foregroundStyle(headerIconColor)

            Text(mandate?.merchant ?? "Purchase approval")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.ink)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let mandate {
                Text("#\(mandate.verificationCode)")
                    .font(.caption.monospaced())
                    .foregroundStyle(ChatTheme.muted.opacity(0.85))
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Verification code \(mandate.verificationCode)")
                    .accessibilityIdentifier("purchase-approval-code")
            }
        }
    }

    @ViewBuilder
    private func orderDetails(_ mandate: PurchaseMandate) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let image = screenshotImage {
                let previewShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                Button {
                    showingScreenshot = true
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, minHeight: 136, maxHeight: 136, alignment: .top)
                            .clipped()
                            .clipShape(previewShape)

                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 28, height: 28)
                            .background(Color.black.opacity(0.58), in: Circle())
                            .padding(8)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Inspect checkout screenshot")
                .accessibilityIdentifier("purchase-approval-inspect-checkout")
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(mandate.items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if item.quantity > 1 {
                            Text("\(item.quantity)×")
                                .font(.subheadline.monospacedDigit().weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                        }
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if let price = item.unitPrice, !price.isEmpty {
                            Text(price)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Total")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                Spacer()
                Text(mandate.totalDisplay)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(ChatTheme.ink)
                    .accessibilityIdentifier("purchase-approval-total")
            }
            .padding(.top, 2)

            compactMetadataDisclosure(mandate)

            statusFooter(mandate)
        }
    }

    @ViewBuilder
    private func compactMetadataDisclosure(_ mandate: PurchaseMandate) -> some View {
        let summaryParts = [
            mandate.paymentMethod.isEmpty ? nil : mandate.paymentMethod,
            mandate.shippingAddress.isEmpty ? nil : mandate.shippingAddress,
        ].compactMap { $0 }

        if !summaryParts.isEmpty || !mandate.groundedOrigin.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showingOrderDetails.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(summaryParts.isEmpty ? "Order details" : summaryParts.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ChatTheme.muted.opacity(0.65))
                            .rotationEffect(.degrees(showingOrderDetails ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("purchase-approval-details-toggle")

                if showingOrderDetails {
                    VStack(alignment: .leading, spacing: 6) {
                        if !mandate.groundedOrigin.isEmpty {
                            detailRow(label: "Site", value: mandate.groundedOrigin, monospaced: true)
                        }
                        if !mandate.shippingAddress.isEmpty {
                            detailRow(label: "Ship to", value: mandate.shippingAddress)
                        }
                        if !mandate.paymentMethod.isEmpty {
                            detailRow(label: "Payment", value: mandate.paymentMethod)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    @ViewBuilder
    private func statusFooter(_ mandate: PurchaseMandate) -> some View {
        let status = effectiveStatus(for: mandate)
        switch status {
        case "consumed":
            HStack(spacing: 6) {
                RiptideIcon(glyph: .check, size: 12, weight: 1.8)
                    .foregroundStyle(ChatTheme.sidebarAccent)
                Text("Order submitted")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .accessibilityIdentifier("purchase-approval-status")
            }
        case "approved":
            HStack(spacing: 6) {
                RiptideIcon(glyph: .check, size: 12, weight: 1.8)
                    .foregroundStyle(ChatTheme.sidebarAccent)
                Text("Approved")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .accessibilityIdentifier("purchase-approval-status")
            }
        case "declined":
            Text("Purchase declined")
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
                .accessibilityIdentifier("purchase-approval-status")
        default:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = mandate.remainingSeconds(now: context.date)
                if remaining <= 0 || expired || status != "pending" {
                    Text("Request expired")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.warning)
                } else if remaining <= 60 {
                    Text("Expires in \(remaining)s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ChatTheme.muted)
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
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                declineButton
                primaryActionButton
            }
        }
    }

    private var declineButton: some View {
        Button {
            decline()
        } label: {
            Text("Decline")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChatTheme.ink)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(ChatTheme.raised, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(submitting)
        .accessibilityIdentifier("purchase-approval-decline")
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        if mandate == nil && !loading {
            Button {
                if !model.connectionPhase.isConnected {
                    Task { await model.reconnectNow() }
                }
                retryCount += 1
            } label: {
                Text("Retry")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .background(ChatTheme.raised, in: Capsule())
            }
            .buttonStyle(.plain)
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
                    Text(submitting ? "Approving…" : "Approve")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(ChatTheme.background)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(
                    isUnavailable ? ChatTheme.muted.opacity(0.45) : ChatTheme.sidebarAccent,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(submitting || isUnavailable)
            .accessibilityLabel("Approve \(mandate.totalDisplay)")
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

    private func refreshMandateStatusSilently() async {
        guard scenePhase == .active, model.connectionPhase.isConnected else { return }
        guard let refreshed = try? await model.readPurchaseMandate(mandateID) else { return }
        mandate = refreshed
        resolvedStatus = nil
        expired = refreshed.isExpired()
        if screenshotImage == nil {
            screenshotImage = refreshed.screenshotData.flatMap(UIImage.init(data:))
        }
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

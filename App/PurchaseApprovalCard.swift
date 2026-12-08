import RiptideCore
import SwiftUI
import UIKit

/// Native Face ID-backed exact-order purchase approval card fetched out-of-band from Agent Signet.
struct PurchaseApprovalCard: View {
    let request: PermissionRequest
    let invitation: PurchaseApprovalInvitation
    let model: AgentChatModel

    @State private var mandate: PurchaseMandate?
    @State private var loading = true
    @State private var submitting = false
    @State private var errorMessage: String?
    @State private var showingScreenshot = false
    @State private var retryCount = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            header

            if loading {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChatTheme.sidebarAccent)
                    Text("Loading verified order from Agent Signet…")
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

            actions
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape.strokeBorder(ChatTheme.attention.opacity(0.4), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .disabled(model.selected.stopping)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("purchase-approval-card")
        .task(id: "\(invitation.mandateID)-\(retryCount)") {
            await loadMandate()
        }
        .sheet(isPresented: $showingScreenshot) {
            if let data = mandate?.screenshotData, let image = UIImage(data: data) {
                PurchaseScreenshotPreviewSheet(
                    image: image,
                    merchant: mandate?.merchant ?? "Checkout",
                    origin: mandate?.groundedOrigin ?? ""
                )
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(ChatTheme.attention)
                .frame(width: 40, height: 40)
                .background(ChatTheme.attention.opacity(0.14), in: Circle())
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
                    Text(request.title)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 6)

            if let mandate {
                Text("#\(mandate.verificationCode)")
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(ChatTheme.muted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ChatTheme.raised, in: Capsule())
                    .accessibilityLabel("Verification code \(mandate.verificationCode)")
            }
        }
    }

    @ViewBuilder
    private func orderDetails(_ mandate: PurchaseMandate) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let data = mandate.screenshotData, let image = UIImage(data: data) {
                Button {
                    showingScreenshot = true
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity)
                            .frame(height: 148)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Label("Inspect checkout", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ChatTheme.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(8)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Inspect checkout screenshot")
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
                }
            }
            .padding(12)
            .background(ChatTheme.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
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

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = mandate.remainingSeconds(now: context.date)
                HStack(spacing: 6) {
                    Image(systemName: remaining > 0 ? "lock.fill" : "clock.badge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(remaining > 0 ? ChatTheme.sidebarAccent : ChatTheme.warning)
                    Text(remaining > 0
                         ? "Bound to this exact checkout page · expires in \(remaining)s"
                         : "This approval request has expired.")
                        .font(.caption)
                        .foregroundStyle(remaining > 0 ? ChatTheme.muted : ChatTheme.warning)
                }
            }
        }
    }

    private func detailRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(ChatTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button("Decline", role: .cancel) {
                decline()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(ChatTheme.muted)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .buttonStyle(.plain)
            .disabled(submitting)
            .accessibilityIdentifier("purchase-approval-decline")

            Spacer(minLength: 6)

            if mandate == nil && !loading {
                Button("Retry") {
                    retryCount += 1
                }
                .buttonStyle(.bordered)
                .tint(ChatTheme.ink)
                .disabled(submitting)
            } else if let mandate {
                let expired = mandate.isExpired() || mandate.status != "pending"
                Button {
                    approve(mandate)
                } label: {
                    HStack(spacing: 7) {
                        if submitting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(ChatTheme.background)
                        } else {
                            Image(systemName: "faceid")
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(submitting ? "Approving…" : "Approve \(mandate.totalDisplay)")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .foregroundStyle(ChatTheme.background)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(
                        expired ? ChatTheme.muted.opacity(0.45) : ChatTheme.sidebarAccent,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(submitting || expired)
                .accessibilityIdentifier("purchase-approval-approve")
            }
        }
    }

    private func loadMandate() async {
        loading = true
        errorMessage = nil
        do {
            let loaded = try await model.readPurchaseMandate(invitation.mandateID)
            mandate = loaded
            if loaded.status != "pending" {
                errorMessage = "Order approval status is '\(loaded.status)'."
            }
        } catch {
            mandate = nil
            errorMessage = error.localizedDescription
        }
        loading = false
    }

    private func approve(_ mandate: PurchaseMandate) {
        guard !submitting else { return }
        if mandate.isExpired() {
            errorMessage = PurchaseApprovalError.expired.localizedDescription
            return
        }
        submitting = true
        errorMessage = nil
        Task {
            defer { submitting = false }
            do {
                let proof = try await PurchaseApprovalSigning.sign(mandate)
                _ = try await model.approvePurchase(
                    request,
                    mandate: mandate,
                    signatureBase64: proof.signatureBase64,
                    publicKeyBase64: proof.publicKeyBase64,
                    deviceID: proof.deviceID,
                    authMethod: proof.authMethod
                )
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
            await model.declinePurchase(request)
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
            ScrollView([.horizontal, .vertical]) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .background(ChatTheme.background)
            .navigationTitle(merchant)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !origin.isEmpty {
                    Text(origin)
                        .font(.caption.monospaced())
                        .foregroundStyle(ChatTheme.muted)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(ChatTheme.surface)
                }
            }
        }
    }
}

import Foundation

/// A structured purchase approval prompt elicited over ACP (never inferred from chat text).
public struct PurchaseApprovalInvitation: Equatable, Sendable {
    public let mandateID: String
    public let optionID: String

    public init?(_ request: PermissionRequest) {
        let prefix = "Approve purchase: "
        guard request.toolCallID?.hasPrefix("clarify-") == true,
              request.options.count == 2,
              request.options.contains(where: { $0.id == "skip" && $0.kind == "reject_once" }),
              let option = request.options.first(where: {
                  $0.id == "choice-0" && $0.kind == "allow_once" && $0.name.hasPrefix(prefix)
              }) else {
            return nil
        }
        let candidate = String(option.name.dropFirst(prefix.count))
        guard Self.isValidMandateID(candidate) else {
            return nil
        }
        mandateID = candidate
        optionID = option.id
    }

    static func isValidMandateID(_ value: String) -> Bool {
        value.wholeMatch(of: /pm_[A-Za-z0-9_-]{8,64}/) != nil
    }
}

/// A non-blocking inline ```` ```purchase-approval ```` markdown block that only carries a mandate ID.
/// Order details, totals, and screenshots are NEVER parsed from chat markdown — they are always
/// fetched directly from Agent Signet over `_riptide/purchase/read`.
public struct PurchaseApprovalBlock: Equatable, Sendable {
    public let mandateID: String

    public init?(jsonSource: String) {
        guard let data = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let raw = (object["mandate_id"] as? String) ?? (object["mandateId"] as? String)
        guard let candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              PurchaseApprovalInvitation.isValidMandateID(candidate) else {
            return nil
        }
        mandateID = candidate
    }
}

public struct PurchaseLineItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let quantity: Int
    public let unitPrice: String?
    public let variant: String?

    public init(id: String? = nil, title: String, quantity: Int, unitPrice: String? = nil, variant: String? = nil) {
        self.id = id ?? "\(title)-\(variant ?? "")-\(quantity)"
        self.title = title
        self.quantity = quantity
        self.unitPrice = unitPrice
        self.variant = variant
    }
}

/// Trusted AP2-style Cart Mandate fetched directly from the host's Agent Signet Hub over ACP.
public struct PurchaseMandate: Equatable, Sendable {
    public static let signingDomain = "agent-signet.purchase.v1"

    public let mandateID: String
    public let mandateSHA256: String
    public let verificationCode: String
    public let status: String
    public let merchant: String
    public let groundedURL: String
    public let groundedOrigin: String
    public let items: [PurchaseLineItem]
    public let totalMinor: Int
    public let currency: String
    public let totalDisplay: String
    public let shippingAddress: String
    public let paymentMethod: String
    public let createdAt: Date
    public let expiresAt: Date
    public let screenshotData: Data?
    public let screenshotMimeType: String?

    public init(
        mandateID: String,
        mandateSHA256: String,
        verificationCode: String,
        status: String,
        merchant: String,
        groundedURL: String,
        groundedOrigin: String,
        items: [PurchaseLineItem],
        totalMinor: Int,
        currency: String,
        totalDisplay: String,
        shippingAddress: String = "",
        paymentMethod: String = "",
        createdAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(180),
        screenshotData: Data? = nil,
        screenshotMimeType: String? = nil
    ) {
        self.mandateID = mandateID
        self.mandateSHA256 = mandateSHA256
        self.verificationCode = verificationCode
        self.status = status
        self.merchant = merchant
        self.groundedURL = groundedURL
        self.groundedOrigin = groundedOrigin
        self.items = items
        self.totalMinor = totalMinor
        self.currency = currency
        self.totalDisplay = totalDisplay
        self.shippingAddress = shippingAddress
        self.paymentMethod = paymentMethod
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.screenshotData = screenshotData
        self.screenshotMimeType = screenshotMimeType
    }

    /// Exact domain-separated message signed by the device's P-256 ECDSA key.
    public var signingMessage: Data {
        Data("\(Self.signingDomain)\n\(mandateSHA256)\n\(mandateID)".utf8)
    }

    /// Follow-up prompt sent after the device signs an inline purchase mandate out-of-band.
    /// The host's Agent Signet still cryptographically verifies approval before any click executes.
    public var completionPrompt: String {
        "Approved purchase \(mandateID) (#\(verificationCode)) for \(totalDisplay) at \(merchant). Call execute_approved_purchase(mandate_id=\"\(mandateID)\") now to complete the order."
    }

    public var approvalSubmission: PurchaseApprovalSubmission {
        PurchaseApprovalSubmission(
            mandateID: mandateID,
            verificationCode: verificationCode,
            totalDisplay: totalDisplay,
            merchant: merchant
        )
    }

    public func remainingSeconds(now: Date = Date()) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now).rounded(.down)))
    }

    public func isExpired(now: Date = Date()) -> Bool {
        status == "expired" || now >= expiresAt
    }

    init?(wire: JSON) {
        guard let mandateID = wire["mandateId"]?.string, !mandateID.isEmpty,
              let mandateSHA256 = wire["mandateSha256"]?.string, mandateSHA256.count == 64,
              let verificationCode = wire["verificationCode"]?.string, !verificationCode.isEmpty,
              let status = wire["status"]?.string, !status.isEmpty,
              let merchant = wire["merchant"]?.string, !merchant.isEmpty,
              let totalDisplay = wire["totalDisplay"]?.string, !totalDisplay.isEmpty,
              let currency = wire["currency"]?.string, !currency.isEmpty,
              let totalMinor = wire["totalMinor"]?.integer, totalMinor > 0,
              let rawItems = wire["items"]?.array, !rawItems.isEmpty else {
            return nil
        }

        let parsedItems: [PurchaseLineItem] = rawItems.enumerated().compactMap { index, entry in
            guard let title = entry["title"]?.string, !title.isEmpty else { return nil }
            let quantity = max(1, entry["quantity"]?.integer ?? 1)
            return PurchaseLineItem(
                id: "\(index)-\(title)",
                title: title,
                quantity: quantity,
                unitPrice: entry["unitPrice"]?.string,
                variant: entry["variant"]?.string
            )
        }
        guard !parsedItems.isEmpty else { return nil }

        let createdEpoch = Self.doubleValue(wire["createdAt"]) ?? 0
        let expiresEpoch = Self.doubleValue(wire["expiresAt"]) ?? 0
        let screenshotData = wire["screenshotBase64"]?.string.flatMap { Data(base64Encoded: $0) }

        self.init(
            mandateID: mandateID,
            mandateSHA256: mandateSHA256.lowercased(),
            verificationCode: verificationCode,
            status: status,
            merchant: merchant,
            groundedURL: wire["groundedUrl"]?.string ?? "",
            groundedOrigin: wire["groundedOrigin"]?.string ?? "",
            items: parsedItems,
            totalMinor: totalMinor,
            currency: currency.uppercased(),
            totalDisplay: totalDisplay,
            shippingAddress: wire["shippingAddress"]?.string ?? "",
            paymentMethod: wire["paymentMethod"]?.string ?? "",
            createdAt: Date(timeIntervalSince1970: createdEpoch),
            expiresAt: Date(timeIntervalSince1970: expiresEpoch),
            screenshotData: screenshotData,
            screenshotMimeType: wire["screenshotMimeType"]?.string
        )
    }

    private static func doubleValue(_ value: JSON?) -> Double? {
        switch value {
        case .number(let n): n
        case .integer(let i): Double(i)
        default: nil
        }
    }
}

public struct PurchaseApprovalDecisionResult: Equatable, Sendable {
    public let mandateID: String
    public let mandateSHA256: String
    public let verificationCode: String
    public let status: String

    public init(mandateID: String, mandateSHA256: String, verificationCode: String, status: String) {
        self.mandateID = mandateID
        self.mandateSHA256 = mandateSHA256
        self.verificationCode = verificationCode
        self.status = status
    }
}

/// Deterministic representation of Riptide's signed purchase approval follow-up turn.
/// Used strictly to render Riptide's own protocol prompt cleanly in transcripts, queues, and previews.
public struct PurchaseApprovalSubmission: Equatable, Hashable, Sendable {
    public let mandateID: String
    public let verificationCode: String
    public let totalDisplay: String
    public let merchant: String

    public init(mandateID: String, verificationCode: String, totalDisplay: String, merchant: String) {
        self.mandateID = mandateID
        self.verificationCode = verificationCode
        self.totalDisplay = totalDisplay
        self.merchant = merchant
    }

    public var displaySummary: String {
        "Approved \(totalDisplay) at \(merchant)"
    }

    public static func parse(_ rawText: String) -> PurchaseApprovalSubmission? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Approved purchase "
        guard trimmed.hasPrefix(prefix) else { return nil }
        let afterPrefix = trimmed.dropFirst(prefix.count)

        guard let codeMarker = afterPrefix.range(of: " (#") else { return nil }
        let mandateID = String(afterPrefix[..<codeMarker.lowerBound])
        guard PurchaseApprovalInvitation.isValidMandateID(mandateID) else { return nil }

        let suffix = ". Call execute_approved_purchase(mandate_id=\"\(mandateID)\") now to complete the order."
        let bodyAndSuffix = afterPrefix[codeMarker.upperBound...]
        guard bodyAndSuffix.hasSuffix(suffix) else { return nil }
        let inner = bodyAndSuffix.dropLast(suffix.count)

        guard let forMarker = inner.range(of: ") for ") else { return nil }
        let verificationCode = String(inner[..<forMarker.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verificationCode.isEmpty else { return nil }

        let amountAndMerchant = inner[forMarker.upperBound...]
        guard let atMarker = amountAndMerchant.range(of: " at ") else { return nil }
        let totalDisplay = String(amountAndMerchant[..<atMarker.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let merchant = String(amountAndMerchant[atMarker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !totalDisplay.isEmpty, !merchant.isEmpty else { return nil }

        return PurchaseApprovalSubmission(
            mandateID: mandateID,
            verificationCode: verificationCode,
            totalDisplay: totalDisplay,
            merchant: merchant
        )
    }

    public static func parseAttributed(_ rawText: String) -> (sender: String?, submission: PurchaseApprovalSubmission)? {
        let attributed = SenderAttribution.parse(rawText)
        guard let submission = parse(attributed.body) else { return nil }
        return (attributed.sender, submission)
    }
}

public enum PurchaseApprovalError: LocalizedError, Equatable, Sendable {
    case unavailable
    case rejected(String)
    case expired

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "This host does not support verified purchase approvals."
        case .rejected(let message):
            message
        case .expired:
            "This purchase approval request has expired."
        }
    }
}

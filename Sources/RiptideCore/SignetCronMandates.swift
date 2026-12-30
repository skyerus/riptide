import Foundation

/// A structured inline ```` ```signet-cron-mandate ```` markdown block proposed by an agent
/// (via `riptide_ui.present_cron_mandate`) when a scheduled job needs an Owner-Sealed Standing Cron Mandate.
///
/// Security invariant: This block is ONLY an untrusted proposal for review. Riptide always verifies
/// live mandate status out-of-band against Agent Signet (`_riptide/signet/overview`) and seals the
/// final user-approved parameters using the owner's hardware Face ID / Passkey key.
public struct SignetCronMandateBlock: Equatable, Sendable {
    public let agentID: String?
    public let jobID: String
    public let name: String
    public let allowedTools: [String]
    public let instruction: String
    public let maxWritesPerRun: Int
    public let schedule: String?
    public let reason: String?

    public init(
        agentID: String? = nil,
        jobID: String,
        name: String,
        allowedTools: [String],
        instruction: String,
        maxWritesPerRun: Int = 25,
        schedule: String? = nil,
        reason: String? = nil
    ) {
        self.agentID = agentID
        self.jobID = jobID
        self.name = name
        self.allowedTools = allowedTools
        self.instruction = instruction
        self.maxWritesPerRun = max(1, min(maxWritesPerRun, 500))
        self.schedule = schedule
        self.reason = reason
    }

    public init?(jsonSource: String) {
        guard let data = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let rawJobID = ((object["job_id"] as? String) ?? (object["jobId"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawJobID.isEmpty, rawJobID.count <= 128 else { return nil }

        let rawName = ((object["name"] as? String) ?? (object["title"] as? String) ?? rawJobID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty, rawName.count <= 160 else { return nil }

        let rawInstruction = (object["instruction"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawInstruction.isEmpty, rawInstruction.count <= 4000 else { return nil }

        let rawToolsAny = (object["allowed_tools"] as? [Any]) ?? (object["allowedTools"] as? [Any]) ?? []
        var cleanTools: [String] = []
        var seen: Set<String> = []
        for item in rawToolsAny {
            guard let s = item as? String else { continue }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 160 else { continue }
            guard !Self.isOverbroadWildcard(trimmed) else { return nil }
            if seen.insert(trimmed).inserted {
                cleanTools.append(trimmed)
            }
        }
        guard !cleanTools.isEmpty, cleanTools.count <= 20 else { return nil }

        let maxWrites = (object["max_writes_per_run"] as? Int)
            ?? (object["maxWritesPerRun"] as? Int)
            ?? 25
        guard (1...500).contains(maxWrites) else { return nil }

        let rawAgent = ((object["agent_id"] as? String) ?? (object["agentId"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSchedule = (object["schedule"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawReason = (object["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        self.init(
            agentID: rawAgent?.isEmpty == false ? rawAgent : nil,
            jobID: rawJobID,
            name: rawName,
            allowedTools: cleanTools,
            instruction: rawInstruction,
            maxWritesPerRun: maxWrites,
            schedule: rawSchedule?.isEmpty == false ? rawSchedule : nil,
            reason: rawReason?.isEmpty == false ? rawReason : nil
        )
    }

    public var id: String { "\(agentID ?? "auto"):\(jobID)" }

    public static func isOverbroadWildcard(_ pattern: String) -> Bool {
        let low = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stripped = low.hasPrefix("mcp:") ? String(low.dropFirst(4)) : low
        return stripped == "*"
            || stripped == "*:*"
            || stripped == "*/*"
            || stripped == "*/*:*"
            || stripped.hasPrefix("*/")
            || stripped.hasPrefix("*:")
    }
}

public struct SignetCronMandateRecord: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let agentID: String
    public let jobID: String
    public let name: String
    public let instruction: String
    public let allowedTools: [String]
    public let maxWritesPerRun: Int
    public let expiresAt: Int?
    public let enabled: Bool
    public let sealed: Bool
    public let sealValid: Bool
    public let sealStatus: String
    public let sealKeyID: String
    public let expired: Bool

    public init(
        id: String,
        agentID: String,
        jobID: String,
        name: String,
        instruction: String,
        allowedTools: [String],
        maxWritesPerRun: Int = 25,
        expiresAt: Int? = nil,
        enabled: Bool = true,
        sealed: Bool = true,
        sealValid: Bool = true,
        sealStatus: String = "valid",
        sealKeyID: String = "",
        expired: Bool = false
    ) {
        self.id = id
        self.agentID = agentID
        self.jobID = jobID
        self.name = name
        self.instruction = instruction
        self.allowedTools = allowedTools
        self.maxWritesPerRun = maxWritesPerRun
        self.expiresAt = expiresAt
        self.enabled = enabled
        self.sealed = sealed
        self.sealValid = sealValid
        self.sealStatus = sealStatus
        self.sealKeyID = sealKeyID
        self.expired = expired
    }

    public var isActiveAndValid: Bool {
        enabled && !expired && sealValid && sealStatus == "valid"
    }

    public var expirationDate: Date? {
        guard let expiresAt, expiresAt > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(expiresAt))
    }

    /// Resolves the `expiresAt` Unix timestamp to forward on edit/re-seal so time-bounded
    /// mandates preserve their existing expiration instead of resetting `expires_at` to `NULL`.
    public static func resolvedExpiresAt(
        existing: SignetCronMandateRecord?,
        override: Int? = nil
    ) -> Int? {
        if let override {
            return override > 0 ? override : nil
        }
        guard let current = existing?.expiresAt, current > 0 else { return nil }
        return current
    }

    public func matchesProposal(_ proposal: SignetCronMandateBlock) -> Bool {
        guard jobID == proposal.jobID else { return false }
        if let propAgent = proposal.agentID, !propAgent.isEmpty, agentID != propAgent {
            return false
        }
        return true
    }

    public func coversProposal(_ proposal: SignetCronMandateBlock) -> Bool {
        guard isActiveAndValid, matchesProposal(proposal) else { return false }
        let existingSet = Set(allowedTools)
        let neededSet = Set(proposal.allowedTools)
        return neededSet.isSubset(of: existingSet)
            && instruction.trimmingCharacters(in: .whitespacesAndNewlines)
                == proposal.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            && maxWritesPerRun == proposal.maxWritesPerRun
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty,
              let jobID = wire["jobId"]?.string ?? wire["job_id"]?.string, !jobID.isEmpty else {
            return nil
        }
        let tools = (wire["allowedTools"]?.array ?? wire["allowed_tools"]?.array ?? [])
            .compactMap(\.string)
            .filter { !$0.isEmpty }
        let rawExpires: Int? = {
            if let value = wire["expiresAt"]?.integer ?? wire["expires_at"]?.integer {
                return value
            }
            if case .number(let num) = wire["expiresAt"] ?? wire["expires_at"], num.isFinite {
                return Int(num)
            }
            return nil
        }()
        self.init(
            id: id,
            agentID: wire["agentId"]?.string ?? wire["agent_id"]?.string ?? "",
            jobID: jobID,
            name: wire["name"]?.string ?? jobID,
            instruction: wire["instruction"]?.string ?? "",
            allowedTools: tools,
            maxWritesPerRun: wire["maxWritesPerRun"]?.integer ?? wire["max_writes_per_run"]?.integer ?? 25,
            expiresAt: rawExpires,
            enabled: wire["enabled"] != .boolean(false),
            sealed: wire["sealed"] == .boolean(true),
            sealValid: wire["sealValid"] == .boolean(true) || wire["seal_valid"] == .boolean(true),
            sealStatus: wire["sealStatus"]?.string ?? wire["seal_status"]?.string ?? "valid",
            sealKeyID: wire["sealKeyId"]?.string ?? wire["seal_key_id"]?.string ?? "",
            expired: wire["expired"] == .boolean(true)
        )
    }
}

public struct SignetOwnerKeyRecord: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let pubkeyHex: String
    public let credentialID: String
    public let keyType: String
    public let active: Bool

    public init(
        id: String,
        label: String,
        pubkeyHex: String,
        credentialID: String = "",
        keyType: String = "",
        active: Bool = true
    ) {
        self.id = id
        self.label = label
        self.pubkeyHex = pubkeyHex
        self.credentialID = credentialID
        self.keyType = keyType
        self.active = active
    }

    init?(wire: JSON) {
        guard let id = wire["id"]?.string, !id.isEmpty else { return nil }
        self.init(
            id: id,
            label: wire["label"]?.string ?? "",
            pubkeyHex: (wire["pubkeyHex"]?.string ?? wire["pubkey_hex"]?.string ?? "").lowercased(),
            credentialID: wire["credentialId"]?.string ?? wire["credential_id"]?.string ?? "",
            keyType: wire["keyType"]?.string ?? wire["key_type"]?.string ?? "",
            active: wire["active"] != .boolean(false)
        )
    }
}

public struct SignetOwnerKeysState: Equatable, Sendable {
    public static let empty = SignetOwnerKeysState(ownerPolicyLockActive: false, passkeyCredentialIDs: [], keys: [])

    public let ownerPolicyLockActive: Bool
    public let passkeyCredentialIDs: [String]
    public let keys: [SignetOwnerKeyRecord]

    public init(
        ownerPolicyLockActive: Bool,
        passkeyCredentialIDs: [String] = [],
        keys: [SignetOwnerKeyRecord] = []
    ) {
        self.ownerPolicyLockActive = ownerPolicyLockActive
        self.passkeyCredentialIDs = passkeyCredentialIDs
        self.keys = keys
    }

    public func isDevicePubkeyEnrolled(_ pubkeyHex: String) -> Bool {
        let needle = pubkeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }
        return keys.contains { $0.active && $0.pubkeyHex == needle }
    }

    init(wire: JSON) {
        let keys = (wire["keys"]?.array ?? []).compactMap(SignetOwnerKeyRecord.init(wire:))
        let creds = (wire["passkeyCredentialIds"]?.array ?? wire["passkey_credential_ids"]?.array ?? [])
            .compactMap(\.string)
            .filter { !$0.isEmpty }
        self.init(
            ownerPolicyLockActive: wire["ownerPolicyLockActive"] == .boolean(true)
                || wire["owner_policy_lock_active"] == .boolean(true),
            passkeyCredentialIDs: creds,
            keys: keys
        )
    }
}

public struct SignetOwnerChallenge: Equatable, Sendable {
    public let challengeID: String
    public let action: String
    public let targetID: String
    public let nonce: String
    public let reason: String
    public let expiresAt: Int
    public let payloadToSign: String

    public init(
        challengeID: String,
        action: String,
        targetID: String,
        nonce: String,
        reason: String,
        expiresAt: Int,
        payloadToSign: String
    ) {
        self.challengeID = challengeID
        self.action = action
        self.targetID = targetID
        self.nonce = nonce
        self.reason = reason
        self.expiresAt = expiresAt
        self.payloadToSign = payloadToSign
    }

    init?(wire: JSON) {
        guard let cid = wire["challengeId"]?.string ?? wire["challenge_id"]?.string, !cid.isEmpty,
              let payload = wire["payloadToSign"]?.string ?? wire["payload_to_sign"]?.string, !payload.isEmpty else {
            return nil
        }
        self.init(
            challengeID: cid,
            action: wire["action"]?.string ?? "",
            targetID: wire["targetId"]?.string ?? wire["target_id"]?.string ?? "",
            nonce: wire["nonce"]?.string ?? "",
            reason: wire["reason"]?.string ?? "",
            expiresAt: wire["expiresAt"]?.integer ?? wire["expires_at"]?.integer ?? 0,
            payloadToSign: payload
        )
    }
}

public struct SignetOwnerAuthRequiredError: LocalizedError, Equatable, Sendable {
    public let challenge: SignetOwnerChallenge
    public let reason: String
    public let passkeyCredentialIDs: [String]

    public var errorDescription: String? {
        reason.isEmpty ? "Face ID approval is required to update Agent Signet policy." : reason
    }

    public init(challenge: SignetOwnerChallenge, reason: String, passkeyCredentialIDs: [String] = []) {
        self.challenge = challenge
        self.reason = reason
        self.passkeyCredentialIDs = passkeyCredentialIDs
    }

    init?(wire: JSON) {
        guard wire["ownerAuthRequired"] == .boolean(true),
              let chJSON = wire["challenge"],
              let ch = SignetOwnerChallenge(wire: chJSON) else {
            return nil
        }
        let creds = (wire["passkeyCredentialIds"]?.array ?? []).compactMap(\.string)
        self.init(
            challenge: ch,
            reason: wire["reason"]?.string ?? ch.reason,
            passkeyCredentialIDs: creds
        )
    }
}

public struct SignetOwnerEnrollResult: Equatable, Sendable {
    public let enrolled: Bool
    public let alreadyEnrolled: Bool
    public let requestID: String
    public let approveURL: URL?
    public let expiresInSeconds: Int

    public init(
        enrolled: Bool,
        alreadyEnrolled: Bool = false,
        requestID: String = "",
        approveURL: URL? = nil,
        expiresInSeconds: Int = 300
    ) {
        self.enrolled = enrolled
        self.alreadyEnrolled = alreadyEnrolled
        self.requestID = requestID
        self.approveURL = approveURL
        self.expiresInSeconds = expiresInSeconds
    }

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true) else { return nil }
        let rawURL = wire["approveUrl"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(
            enrolled: wire["enrolled"] == .boolean(true),
            alreadyEnrolled: wire["alreadyEnrolled"] == .boolean(true),
            requestID: wire["requestId"]?.string ?? "",
            approveURL: rawURL.isEmpty ? nil : URL(string: rawURL),
            expiresInSeconds: wire["expiresInSeconds"]?.integer ?? 300
        )
    }
}

public struct SignetOwnerEnrollStatus: Equatable, Sendable {
    public let requestID: String
    public let status: String
    public let enrolled: Bool

    init?(wire: JSON) {
        guard wire["ok"] == .boolean(true) else { return nil }
        self.requestID = wire["requestId"]?.string ?? ""
        self.status = wire["status"]?.string ?? ""
        self.enrolled = wire["enrolled"] == .boolean(true)
    }
}

public struct SignetToolChipDescriptor: Equatable, Hashable, Identifiable, Sendable {
    public let raw: String
    public let service: String
    public let action: String
    public let integrationID: String

    public var id: String { raw }

    public var displayTitle: String {
        if service.isEmpty { return action }
        return "\(service) · \(action)"
    }
}

public enum SignetToolLabeler {
    /// Convert a raw tool pattern like `freeagent/sable:update_bank_transaction_explanation`
    /// into a clean, phone-legible descriptor while keeping the raw URI for inspection.
    public static func describe(_ rawTool: String) -> SignetToolChipDescriptor {
        let trimmed = rawTool.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.lowercased().hasPrefix("mcp:") ? String(trimmed.dropFirst(4)) : trimmed
        let parts = stripped.split(separator: ":", maxSplits: 1).map(String.init)
        let prefix = parts.count == 2 ? parts[0] : ""
        let toolPart = parts.count == 2 ? parts[1] : stripped

        let scopeParts = prefix.split(separator: "/", maxSplits: 1).map(String.init)
        let integrationID = (scopeParts.first ?? "").lowercased()
        let instanceID = scopeParts.count == 2 ? scopeParts[1] : ""

        let prettyIntegration: String = switch integrationID {
        case "freeagent": "FreeAgent"
        case "google-gmail", "gmail": "Gmail"
        case "google-workspace": "Workspace"
        case "google-drive": "Drive"
        case "google-calendar": "Calendar"
        case "github": "GitHub"
        case "supabase": "Supabase"
        case "netlify": "Netlify"
        case "slack": "Slack"
        case "linear": "Linear"
        case "sentry": "Sentry"
        case "": ""
        default: integrationID.replacingOccurrences(of: "-", with: " ").capitalized
        }

        let service: String
        if !prettyIntegration.isEmpty && !instanceID.isEmpty && instanceID != "*" && instanceID != "default" && instanceID != "personal" {
            service = "\(prettyIntegration) (\(instanceID))"
        } else {
            service = prettyIntegration
        }

        let action: String
        if toolPart == "*" {
            action = "All non-destructive tools"
        } else {
            action = toolPart
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .split(separator: " ")
                .map { word in
                    let low = word.lowercased()
                    if low == "pdf" || low == "id" || low == "sql" || low == "api" || low == "pr" || low == "url" {
                        return low.uppercased()
                    }
                    return word.prefix(1).uppercased() + word.dropFirst()
                }
                .joined(separator: " ")
        }

        return SignetToolChipDescriptor(
            raw: trimmed,
            service: service,
            action: action.isEmpty ? trimmed : action,
            integrationID: integrationID
        )
    }
}

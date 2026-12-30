import Foundation

public struct AgentTarget: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let mainSessionID: String
    public let cwd: String
    public let activityTitle: String?

    public init(id: String, name: String, mainSessionID: String, cwd: String, activityTitle: String? = nil) {
        self.id = id
        self.name = name
        self.mainSessionID = mainSessionID
        self.cwd = cwd
        self.activityTitle = activityTitle
    }

    public static let demos = [
        AgentTarget(id: "openclaw", name: "OpenClaw", mainSessionID: "demo-openclaw-main", cwd: "/demo"),
        AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "demo-hermes-main", cwd: "/demo")
    ]
}

#if DEBUG
public actor FixtureTransport: ACPTransport {
    public nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let output: AsyncThrowingStream<Data, any Error>.Continuation
    private let file: URL?
    private let pace: Duration
    private let historyDelay: Duration
    private let catalogDelay: Duration
    private let imageDelay: Duration
    private let jobsDelay: Duration
    private let usageDelay: Duration
    private let signetDelay: Duration
    private let pairingDemo: Bool
    private let progressDemo: Bool
    private let compactionDemo: Bool
    private let antigravityDemo: Bool
    private let shoppingDemo: Bool
    private let inlinePurchaseDemo: Bool
    private let multiUserDemo: Bool
    private let actionCardDemo: Bool
    private let actionCardRecoveryDemo: Bool
    private let nativeDemoShowcase: Bool
    private let browserDemo: Bool
    private let signetOAuthDemo: Bool
    private let cronMandateDemo: Bool
    private let jobsDemo: Bool
    private let chatImageDemo: Bool
    private let longHistoryDemo: Bool
    private let localSender: String?
    private let purchaseScreenshotBase64: String?
    private let chatImageData: Data?
    private static let fixtureChatImageID = UUID(uuidString: "7B10E5D2-4A89-4C12-9F31-8E6D2C4A9011")!
    private let reportsContextOnLoad: Bool
    private var timeoutOnSteer: Bool
    private var startObservedTurn: Bool
    private var purchaseMandateStatus = "pending"
    private var signetPendingFlows: [String: (integrationID: String, instanceID: String, label: String, scopes: String, oauthClientKey: String)] = [:]
    private var signetSavedOAuthClients: Set<String> = ["github", "google-workspace", "google-gmail", "google-drive", "google-calendar", "google-colab", "slack", "linear"]
    private var signetConnectedUpstreams: [(integrationID: String, instanceID: String, accountID: String, label: String, authType: String, url: String, oauthClientKey: String, clientIDPreview: String)] = [
        ("google-workspace", "sable-house", "google-workspace-sable-house", "Google Workspace (Sable House)", "oauth2", "", "vault:google-workspace-sable-house", "2222222222…googleuser.com"),
        ("google-gmail", "studio", "gmail-studio", "Studio Gmail (studio)", "oauth2", "", "vault:gmail-studio", "8515126104…rcontent.com"),
    ]
    private var signetAgents: [(id: String, name: String, grants: [(integration: String, instance: String)])] = [
        ("hermes", "Hermes", [("google-workspace", "sable-house"), ("github", "personal"), ("google-gmail", "studio")]),
        ("sable-socials", "Sable Socials", [("google-workspace", "sable-house")]),
    ]
    private var signetCronMandates: [(id: String, agentID: String, jobID: String, name: String, instruction: String, allowedTools: [String], maxWritesPerRun: Int, enabled: Bool)] = [
        (
            "cmnd_fixture01",
            "sable-socials",
            "job_weekly_digest",
            "Weekly Slack & Drive Sync",
            "Append verified weekly metrics to the shared Google Workspace tracker and draft a Slack summary in #ops. Never delete files or send external emails.",
            ["google-workspace/sable-house:sheets_append_rows", "slack/workspace:post_message"],
            15,
            true
        ),
    ]
    private var signetOwnerKeys: [(id: String, label: String, pubkeyHex: String, keyType: String)] = []
    private var signetJudgeProvider = "agy-cli"
    private var signetJudgeModel = "gemini-4-hydrogen-low"
    private static let observedAdmissionID = "fixture-observed-reply"
    private static let fixtureMandateID = "pm_fixture01aero"
    private static let fixtureMandateSHA256 = "7f4c29a1e8b304d6c21a9f5087e4d3b2a1c0f9e8d7c6b5a4938271605f4e3d2c"
    private static let fixtureVerificationCode = "7F4C-29A1"
    private let cwd: String
    private let mainSessionID: String
    private var fixtureJobs: [JSON]
    private var sessions: [SavedSession]
    private var turns: [String: Turn] = [:]
    private var approvals: [JSON: String] = [:]
    private static let demoProfiles = ["northstar-studio-accountant", "brackenfield-trading-accountant"]

    private struct SavedSession: Codable {
        let id: String
        var title: String
        var updates: [JSON]
        var model: String?
        var effort: String?
        var serviceTier: String?
        var runtime: String?
    }

    private struct Turn {
        let id: JSON
        let toolID: String
        let response: [String]
        var pairingIndex = 0
        var work: Task<Void, Never>?
    }

    public init(target: AgentTarget, file: URL? = nil, pace: Duration = .milliseconds(280),
                catalog: [String] = [], historyDelay: Duration = .zero, catalogDelay: Duration = .zero,
                imageDelay: Duration = .zero, jobsDelay: Duration = .zero, usageDelay: Duration = .zero,
                signetDelay: Duration = .zero, pairingDemo: Bool = false,
                progressDemo: Bool = false, observedTurnDemo: Bool = false, compactionDemo: Bool = false,
                antigravityDemo: Bool = false, shoppingDemo: Bool = false, inlinePurchaseDemo: Bool = false,
                multiUserDemo: Bool = false, actionCardDemo: Bool = false, actionCardRecoveryDemo: Bool = false, nativeDemoShowcase: Bool = false,
                browserDemo: Bool = false, signetOAuthDemo: Bool = false, cronMandateDemo: Bool = false, jobsDemo: Bool = false,
                chatImageDemo: Bool = false,
                longHistoryDemo: Bool = false,
                localSender: String? = nil,
                purchaseScreenshotData: Data? = nil,
                chatImageData: Data? = nil,
                timeoutOnSteer: Bool = false, reportsContextOnLoad: Bool = true) throws {
        (incoming, output) = AsyncThrowingStream.makeStream()
        self.file = file
        self.pace = pace
        self.historyDelay = historyDelay
        self.catalogDelay = catalogDelay
        self.imageDelay = imageDelay
        self.jobsDelay = jobsDelay
        self.usageDelay = usageDelay
        self.signetDelay = signetDelay
        self.pairingDemo = pairingDemo
        self.progressDemo = progressDemo
        self.compactionDemo = compactionDemo
        self.antigravityDemo = antigravityDemo
        self.shoppingDemo = shoppingDemo
        self.inlinePurchaseDemo = inlinePurchaseDemo
        self.multiUserDemo = multiUserDemo
        self.actionCardDemo = actionCardDemo
        self.actionCardRecoveryDemo = actionCardRecoveryDemo
        self.nativeDemoShowcase = nativeDemoShowcase
        self.browserDemo = browserDemo
        self.signetOAuthDemo = signetOAuthDemo
        self.cronMandateDemo = cronMandateDemo
        self.jobsDemo = jobsDemo
        self.chatImageDemo = chatImageDemo
        self.longHistoryDemo = longHistoryDemo
        self.localSender = SenderAttribution.validName(localSender) ?? ((multiUserDemo || actionCardDemo || actionCardRecoveryDemo) ? "Skye" : nil)
        self.purchaseScreenshotBase64 = purchaseScreenshotData?.base64EncodedString()
        self.chatImageData = chatImageData
        self.timeoutOnSteer = timeoutOnSteer
        self.reportsContextOnLoad = reportsContextOnLoad
        startObservedTurn = observedTurnDemo
        cwd = target.cwd
        mainSessionID = target.mainSessionID
        fixtureJobs = Self.defaultFixtureJobs(for: target.id)
        if let file, FileManager.default.fileExists(atPath: file.path),
           ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_SHRINK_PHASE"] != "2" {
            sessions = try JSONDecoder().decode([SavedSession].self, from: Data(contentsOf: file))
        } else {
            let initialUpdates: [JSON]
            if chatImageDemo {
                initialUpdates = [
                    Self.chunk("user_message_chunk", id: "img-demo-prompt", text: "Render the Moonpool twilight concept art."),
                    Self.chunk("agent_message_chunk", id: "img-demo-reply", text: "Here is the twilight concept render:"),
                    [
                        "sessionUpdate": "agent_message_chunk",
                        "_meta": ["app.riptide.generatedImage": .string(Self.fixtureChatImageID.uuidString.lowercased())],
                        "content": ["type": "image", "mimeType": "image/png", "data": ""]
                    ]
                ]
            } else if longHistoryDemo {
                initialUpdates = Self.longHistoryWelcomeUpdates
            } else if jobsDemo {
                initialUpdates = Self.jobsDemoWelcomeUpdates
            } else if cronMandateDemo {
                initialUpdates = Self.cronMandateWelcomeUpdates
            } else if signetOAuthDemo {
                initialUpdates = Self.signetOAuthWelcomeUpdates
            } else if browserDemo {
                initialUpdates = Self.browserDemoWelcomeUpdates
            } else if nativeDemoShowcase {
                initialUpdates = Self.nativeDemoWelcomeUpdates
            } else if actionCardRecoveryDemo {
                initialUpdates = Self.actionCardRecoveryWelcomeUpdates
            } else if actionCardDemo {
                initialUpdates = Self.actionCardWelcomeUpdates
            } else if multiUserDemo {
                initialUpdates = Self.multiUserWelcomeUpdates
            } else if inlinePurchaseDemo {
                initialUpdates = Self.inlinePurchaseWelcomeUpdates
            } else if shoppingDemo {
                initialUpdates = Self.shoppingWelcomeUpdates
            } else {
                initialUpdates = [
                    Self.chunk("agent_message_chunk", id: "welcome", text:
                        "**This is your main chat.** Come back here to pick up where you left off.\n\n"
                        + "Ask me for a quick project rundown, or start another chat to keep a topic separate.")
                ]
            }
            sessions = [
                SavedSession(id: target.mainSessionID, title: "Main Chat", updates: initialUpdates)
            ]
            if compactionDemo {
                sessions[0].updates += [
                    Self.legacyCompaction(id: "fixture-earlier-compaction"),
                    Self.chunk("agent_message_chunk", id: "after-compaction", text: "I finished reviewing the draft.")
                ]
            }
            sessions += catalog.enumerated().map { index, title in
                let id = "\(target.id)-sample-\(index + 1)"
                return SavedSession(id: id, title: title, updates: [
                    Self.chunk("agent_message_chunk", id: "arrival-\(id)", text: "Fixture chat: \(title)")
                ])
            }
        }
    }

    deinit { output.finish() }

    public func send(_ message: Data) async throws {
        let packet = try JSONDecoder().decode(JSON.self, from: message)
        let params = packet["params"] ?? [:]
        let sessionID = params["sessionId"]?.string ?? ""
        guard let method = packet["method"]?.string else {
            if let id = packet["id"], let session = approvals.removeValue(forKey: id) {
                if pairingDemo {
                    continuePairing(in: session)
                } else {
                    let optionID = packet["result"]?["outcome"]?["optionId"]?.string
                    let allowed = optionID == "allow-once" || optionID == "choice-0"
                    continueTurn(in: session, allowed: allowed)
                }
            }
            return
        }
        if method == "session/cancel" {
            cancel(sessionID)
            return
        }
        guard let id = packet["id"] else { return }
        do {
            switch method {
            case "initialize":
                var meta: [String: JSON] = [
                    "riptide.app/attachments": .integer(1),
                    "riptide.app/steering-attachments": .integer(1),
                    "riptide.app/usage": .integer(1),
                    "riptide.app/jobs": .integer(1),
                    "riptide.app/demo-media": .integer(1),
                    "riptide.app/signet-oauth": .integer(1)
                ]
                if shoppingDemo || inlinePurchaseDemo {
                    meta["riptide.app/purchase-approval"] = .integer(1)
                }
                if let localSender {
                    meta[SenderAttribution.wireMetadataKey] = .string(localSender)
                }
                emit(.reply(id, result: [
                    "protocolVersion": .integer(1),
                    "agentCapabilities": ["loadSession": .boolean(true), "sessionCapabilities": ["list": [:]],
                                          "promptCapabilities": ["image": .boolean(true)],
                                          "_meta": .object(meta)]
                ]))
            case "_riptide/purchase/read":
                guard shoppingDemo || inlinePurchaseDemo else {
                    emit(.failure(id, code: -32601, message: "Unsupported fixture method."))
                    return
                }
                let mandateID = params["mandateId"]?.string ?? Self.fixtureMandateID
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "mandate": fixturePurchaseMandate(mandateID: mandateID)
                ]))
            case "_riptide/purchase/decide":
                guard shoppingDemo || inlinePurchaseDemo else {
                    emit(.failure(id, code: -32601, message: "Unsupported fixture method."))
                    return
                }
                let mandateID = params["mandateId"]?.string ?? Self.fixtureMandateID
                let decision = params["decision"]?.string ?? "decline"
                purchaseMandateStatus = decision == "approve" ? "approved" : "declined"
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "mandateId": .string(mandateID),
                    "mandateSha256": .string(Self.fixtureMandateSHA256),
                    "verificationCode": .string(Self.fixtureVerificationCode),
                    "status": .string(purchaseMandateStatus)
                ]))
            case "_riptide/signet/status":
                emit(.reply(id, result: fixtureSignetStatus()))
            case "_riptide/signet/overview":
                if signetDelay > .zero { try await Task.sleep(for: signetDelay) }
                emit(.reply(id, result: fixtureSignetOverview()))
            case "_riptide/signet/oauth/client/save":
                let integrationID = (params["integrationId"]?.string ?? "").lowercased()
                let clientID = params["clientId"]?.string ?? ""
                guard !integrationID.isEmpty, !clientID.isEmpty else {
                    emit(.reply(id, result: ["ok": .boolean(false), "error": .string("OAuth Client ID is required.")]))
                    return
                }
                signetSavedOAuthClients.insert(integrationID)
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "integrationId": .string(integrationID),
                    "clientId": .string(clientID),
                    "hasClientSecret": .boolean(!(params["clientSecret"]?.string ?? "").isEmpty),
                ]))
            case "_riptide/signet/connect":
                let integrationID = (params["integrationId"]?.string ?? "").lowercased()
                let instanceID = (params["instanceId"]?.string ?? "personal").lowercased()
                let label = params["label"]?.string?.isEmpty == false
                    ? params["label"]!.string!
                    : "\(Self.fixtureSignetProviderName(integrationID)) (\(instanceID))"
                let authType = params["authType"]?.string ?? "api_key"
                let url = params["url"]?.string ?? ""
                guard !integrationID.isEmpty else {
                    emit(.reply(id, result: ["ok": .boolean(false), "error": .string("Integration ID is required.")]))
                    return
                }
                let accountID = authType == "none" ? "" : "\(integrationID)-\(instanceID)"
                if !signetConnectedUpstreams.contains(where: { $0.integrationID == integrationID && $0.instanceID == instanceID }) {
                    signetConnectedUpstreams.append((integrationID, instanceID, accountID, label, authType, url, "", ""))
                }
                for idx in signetAgents.indices {
                    if !signetAgents[idx].grants.contains(where: { $0.integration == integrationID && $0.instance == instanceID }) {
                        signetAgents[idx].grants.append((integrationID, instanceID))
                    }
                }
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "accountId": .string(accountID),
                    "integrationId": .string(integrationID),
                    "instanceId": .string(instanceID),
                    "upstreamId": .string("\(integrationID)/\(instanceID)"),
                    "label": .string(label),
                    "authType": .string(authType),
                    "grantedAgents": .array(signetAgents.map { .string($0.id) }),
                ]))
            case "_riptide/signet/disconnect":
                let upstreamID = params["upstreamId"]?.string ?? ""
                signetConnectedUpstreams.removeAll { "\($0.integrationID)/\($0.instanceID)" == upstreamID }
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "upstreamId": .string(upstreamID),
                    "deletedUpstream": .boolean(true),
                    "deletedAccount": .boolean(true),
                ]))
            case "_riptide/signet/agent/grants":
                let agentID = params["agentId"]?.string ?? ""
                let rawGrants = params["grants"]?.array ?? []
                let parsedGrants: [(integration: String, instance: String)] = rawGrants.compactMap { g in
                    guard let integ = g["integration"]?.string, !integ.isEmpty else { return nil }
                    return (integ, g["instance"]?.string ?? "*")
                }
                guard let idx = signetAgents.firstIndex(where: { $0.id == agentID }) else {
                    emit(.reply(id, result: ["ok": .boolean(false), "error": .string("Agent not found.")]))
                    return
                }
                signetAgents[idx].grants = parsedGrants
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "agent": fixtureSignetAgentJSON(signetAgents[idx]),
                ]))
            case "_riptide/signet/cron-mandate/upsert":
                let aid = params["agentId"]?.string ?? "hermes"
                let jid = params["jobId"]?.string ?? ""
                let name = params["name"]?.string ?? jid
                let instr = params["instruction"]?.string ?? ""
                let tools = (params["allowedTools"]?.array ?? []).compactMap(\.string).filter { !$0.isEmpty }
                let cap = params["maxWritesPerRun"]?.integer ?? 25
                let enabled = params["enabled"] != .boolean(false)
                guard !jid.isEmpty, !instr.isEmpty, !tools.isEmpty else {
                    emit(.reply(id, result: ["ok": .boolean(false), "error": .string("Job ID, instruction, and allowed tools are required.")]))
                    return
                }
                let challengeID = params["ownerChallengeId"]?.string ?? ""
                let sigHex = params["ownerSignatureHex"]?.string ?? ""
                if !signetOwnerKeys.isEmpty && (challengeID.isEmpty || sigHex.isEmpty) {
                    emit(.reply(id, result: [
                        "ok": .boolean(false),
                        "ownerAuthRequired": .boolean(true),
                        "reason": .string("Seal standing cron mandate '\(name)' for '\(aid)'"),
                        "passkeyCredentialIds": .array([]),
                        "challenge": [
                            "challengeId": .string("oadm_fixture_\(jid)"),
                            "action": .string("upsert_cron_mandate"),
                            "targetId": .string("\(aid):\(jid)"),
                            "nonce": .string("fixturenonce12345678"),
                            "reason": .string("Seal standing cron mandate '\(name)'"),
                            "expiresAt": .integer(Int(Date.now.timeIntervalSince1970) + 90),
                            "payloadToSign": .string("signet-cron-mandate-v1\nagent=\(aid)\njob_id=\(jid)\nnonce=fixturenonce12345678"),
                        ],
                    ]))
                    return
                }
                let mandateID: String
                if let existingIdx = signetCronMandates.firstIndex(where: { $0.agentID == aid && $0.jobID == jid }) {
                    mandateID = signetCronMandates[existingIdx].id
                    signetCronMandates[existingIdx] = (mandateID, aid, jid, name, instr, tools, cap, enabled)
                } else {
                    mandateID = "cmnd_\(UUID().uuidString.prefix(8).lowercased())"
                    signetCronMandates.append((mandateID, aid, jid, name, instr, tools, cap, enabled))
                }
                let saved = signetCronMandates.first { $0.id == mandateID }!
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "mandate": fixtureSignetCronMandateJSON(saved),
                ]))
            case "_riptide/signet/cron-mandate/delete":
                let mid = params["mandateId"]?.string ?? ""
                signetCronMandates.removeAll { $0.id == mid }
                emit(.reply(id, result: ["ok": .boolean(true), "deleted": .boolean(true)]))
            case "_riptide/signet/owner-key/enroll":
                let pk = (params["pubkeyHex"]?.string ?? "").lowercased()
                let label = params["label"]?.string ?? "Riptide iPhone Face ID"
                let keyType = params["keyType"]?.string ?? "ios_secure_enclave"
                if !pk.isEmpty && !signetOwnerKeys.contains(where: { $0.pubkeyHex == pk }) {
                    signetOwnerKeys.append(("own_ios_\(UUID().uuidString.prefix(6).lowercased())", label, pk, keyType))
                }
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "enrolled": .boolean(true),
                    "alreadyEnrolled": .boolean(false),
                    "requestId": .string(""),
                    "approveUrl": .string(""),
                ]))
            case "_riptide/signet/owner-key/status":
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "requestId": .string(params["requestId"]?.string ?? ""),
                    "status": .string("approved"),
                    "enrolled": .boolean(true),
                ]))
            case "_riptide/signet/agent/create":
                let aid = (params["id"]?.string ?? "").lowercased()
                let name = params["name"]?.string?.isEmpty == false ? params["name"]!.string! : aid
                guard !aid.isEmpty else {
                    emit(.reply(id, result: ["ok": .boolean(false), "error": .string("Agent ID is required.")]))
                    return
                }
                let entry: (id: String, name: String, grants: [(integration: String, instance: String)]) = (aid, name, [])
                signetAgents.append(entry)
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "agent": fixtureSignetAgentJSON(entry),
                    "token": .string("sig_fixture_\(aid)_token"),
                ]))
            case "_riptide/signet/judge/update":
                signetJudgeProvider = params["provider"]?.string ?? signetJudgeProvider
                signetJudgeModel = params["model"]?.string ?? signetJudgeModel
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "judge": [
                        "provider": .string(signetJudgeProvider),
                        "model": .string(signetJudgeModel),
                        "baseUrl": .string(""),
                        "timeoutSeconds": .number(15),
                    ],
                ]))
            case "_riptide/signet/judge/test":
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "latencyMs": .integer(38),
                    "decision": .string("allow"),
                    "confidence": .number(0.97),
                    "reason": .string("Tool call matches the user's explicit request."),
                    "provider": .string(signetJudgeProvider),
                    "model": .string(signetJudgeModel),
                ]))
            case "_riptide/signet/escalation/resolve":
                emit(.reply(id, result: ["ok": .boolean(true)]))
            case "_riptide/signet/oauth/start":
                let integrationID = (params["integrationId"]?.string ?? "github").lowercased()
                let instanceID = (params["instanceId"]?.string ?? "personal").lowercased()
                let label = params["label"]?.string ?? "\(Self.fixtureSignetProviderName(integrationID)) (\(instanceID))"
                let scopes = params["scopes"]?.string ?? Self.fixtureSignetDefaultScopes(integrationID)
                let redirectURI = params["redirectUri"]?.string ?? SignetOAuthStart.defaultRedirectURI
                let oauthClientKey = params["oauthClientKey"]?.string ?? ""
                let state = "st_fixture_\(integrationID)_\(instanceID)"
                signetPendingFlows[state] = (integrationID, instanceID, label, scopes, oauthClientKey)
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "authorizeUrl": .string("riptide-fixture://signet/oauth/authorize?state=\(state)&code=gh_fixture_code_9481"),
                    "state": .string(state),
                    "redirectUri": .string(redirectURI),
                    "accountId": .string("\(integrationID)-\(instanceID)"),
                    "integrationId": .string(integrationID),
                    "instanceId": .string(instanceID),
                    "providerName": .string(Self.fixtureSignetProviderName(integrationID)),
                    "scopes": .string(scopes)
                ]))
            case "_riptide/signet/oauth/complete":
                let state = params["state"]?.string ?? ""
                let code = params["code"]?.string ?? ""
                guard let flow = signetPendingFlows.removeValue(forKey: state), !code.isEmpty else {
                    emit(.reply(id, result: [
                        "ok": .boolean(false),
                        "error": .string("Expired or unknown OAuth state.")
                    ]))
                    return
                }
                let accountID = "\(flow.integrationID)-\(flow.instanceID)"
                let preview = Self.fixtureSignetClientPreview(integrationID: flow.integrationID, clientKey: flow.oauthClientKey)
                if let idx = signetConnectedUpstreams.firstIndex(where: { $0.integrationID == flow.integrationID && $0.instanceID == flow.instanceID }) {
                    signetConnectedUpstreams[idx].label = flow.label
                    if !flow.oauthClientKey.isEmpty {
                        signetConnectedUpstreams[idx].oauthClientKey = flow.oauthClientKey
                    }
                    if !preview.isEmpty {
                        signetConnectedUpstreams[idx].clientIDPreview = preview
                    }
                } else {
                    signetConnectedUpstreams.append((flow.integrationID, flow.instanceID, accountID, flow.label, "oauth2", "", flow.oauthClientKey, preview))
                }
                for idx in signetAgents.indices {
                    if !signetAgents[idx].grants.contains(where: { $0.integration == flow.integrationID && $0.instance == flow.instanceID }) {
                        signetAgents[idx].grants.append((flow.integrationID, flow.instanceID))
                    }
                }
                emit(.reply(id, result: [
                    "ok": .boolean(true),
                    "accountId": .string(accountID),
                    "integrationId": .string(flow.integrationID),
                    "instanceId": .string(flow.instanceID),
                    "upstreamId": .string("\(flow.integrationID)/\(flow.instanceID)"),
                    "label": .string(flow.label),
                    "scopes": .string(flow.scopes),
                    "grantedAgents": .array(signetAgents.map { .string($0.id) })
                ]))
            case "_riptide/usage/read":
                if usageDelay > .zero { try await Task.sleep(for: usageDelay) }
                let runtime = params["runtime"]?.string
                emit(.reply(id, result: subscriptionUsagePayload(runtime: runtime)))
            case "_riptide/jobs/list":
                if jobsDelay > .zero { try await Task.sleep(for: jobsDelay) }
                emit(.reply(id, result: fixtureJobsPayload()))
            case "_riptide/image/read":
                if imageDelay > .zero { try await Task.sleep(for: imageDelay) }
                guard let imageData = chatImageData,
                      let rawID = params["imageId"]?.string,
                      let requestedID = UUID(uuidString: rawID),
                      requestedID == Self.fixtureChatImageID,
                      let offset = params["offset"]?.integer,
                      offset >= 0, offset < imageData.count else {
                    emit(.failure(id, code: -32602, message: "Generated image not found."))
                    return
                }
                let end = min(offset + 512 * 1024, imageData.count)
                let slice = imageData[offset..<end]
                emit(.reply(id, result: [
                    "data": .string(slice.base64EncodedString()),
                    "done": .boolean(end >= imageData.count)
                ]))
            case "_riptide/jobs/mutate":
                let jobID = params["jobId"]?.string ?? ""
                let action = params["action"]?.string ?? ""
                emit(.reply(id, result: mutateFixtureJob(jobID: jobID, action: action)))
            case "_riptide/media/read":
                guard let rawAssetID = params["assetId"]?.string,
                      let assetID = UUID(uuidString: rawAssetID),
                      let offset = params["offset"]?.integer,
                      offset >= 0, offset % DemoArtifact.mediaChunkSize == 0,
                      let asset = FixtureDemoMedia.asset(for: assetID),
                      offset < asset.data.count else {
                    emit(.failure(id, code: -32602, message: "Demo media asset not found."))
                    return
                }
                let end = min(offset + DemoArtifact.mediaChunkSize, asset.data.count)
                let slice = asset.data[offset..<end]
                emit(.reply(id, result: [
                    "data": .string(slice.base64EncodedString()),
                    "mimeType": .string(asset.mimeType),
                    "size": .integer(asset.data.count),
                    "sha256": .string(asset.sha256 ?? ""),
                    "done": .boolean(end >= asset.data.count)
                ]))
            case "session/list":
                if catalogDelay > .zero { try await Task.sleep(for: catalogDelay) }
                emit(.reply(id, result: ["sessions": .array(sessions.map { session in
                    ["sessionId": .string(session.id), "title": .string(session.title), "cwd": .string(cwd)]
                })]))
            case "session/new":
                let newID = UUID().uuidString
                sessions.insert(SavedSession(id: newID, title: "Untitled chat", updates: []), at: 0)
                do { try save() }
                catch { sessions.removeFirst(); throw error }
                emit(.reply(id, result: ["sessionId": .string(newID), "configOptions": configuration(sessions[0])]))
                reportUsage(for: sessions[0])
            case "session/load":
                if historyDelay > .zero { try await Task.sleep(for: historyDelay) }
                guard let index = index(of: sessionID) else {
                    emit(.failure(id, code: -32602, message: "This conversation is no longer available."))
                    return
                }
                if startObservedTurn, sessionID == mainSessionID {
                    startObservedTurn = false
                    try record(Self.chunk("user_message_chunk", id: "observed-prompt", text: "Review the project"),
                               in: sessionID, live: false)
                    turns[sessionID] = Turn(id: .null, toolID: "observed-tool", response: [])
                }
                for update in sessions[index].updates { stream(update, in: sessionID) }
                let observing = turns[sessionID]?.id == JSON.null
                if observing { reportObservedTurn(working: true, in: sessionID) }
                if reportsContextOnLoad { reportUsage(for: sessions[index]) }
                emit(.reply(id, result: ["configOptions": configuration(sessions[index])]))
                if observing, !approvals.values.contains(sessionID) {
                    begin(in: sessionID, id: .null, needsApproval: true)
                }
            case "session/set_config_option":
                guard let index = index(of: sessionID), let option = params["configId"]?.string,
                      let value = params["value"]?.string,
                      let allowed = configuration(sessions[index]).array?.first(where: { $0["id"]?.string == option }),
                      allowed["options"]?.array?.contains(where: { $0["value"]?.string == value }) == true else {
                    emit(.failure(id, code: -32602, message: "This option is not available in this chat."))
                    return
                }
                let previous = sessions[index]
                if option == "execution_runtime" {
                    sessions[index].runtime = value
                } else if option == "model" || option == "antigravity_model" {
                    sessions[index].model = value
                    if value == "atlas-mini", previous.effort == "high" { sessions[index].effort = "medium" }
                } else if option == "service_tier" {
                    sessions[index].serviceTier = value
                } else {
                    sessions[index].effort = value
                }
                do { try save() }
                catch { sessions[index] = previous; throw error }
                emit(.reply(id, result: ["configOptions": configuration(sessions[index])]))
                reportUsage(for: sessions[index])
            case "_riptide/session/steer":
                let steerText: String
                if let blocks = params["prompt"]?.array, !blocks.isEmpty {
                    steerText = blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
                } else if let text = params["text"]?.string, !text.isEmpty {
                    steerText = text
                } else {
                    emit(.failure(id, code: -32602, message: "Enter a follow-up message."))
                    return
                }
                if let turn = turns[sessionID],
                   params["admissionId"]?.string == (turn.id == .null ? Self.observedAdmissionID : nil) {
                    if timeoutOnSteer {
                        timeoutOnSteer = false
                        try recordTool(turn, status: "failed", in: sessionID)
                        emit(.failure(id, code: -32000, message: "Follow-up delivery could not be confirmed."))
                        finish(sessionID, reason: "end_turn", timedOut: true)
                        return
                    }
                    let stampedSteer = localSender.map { SenderAttribution.stamp(steerText, sender: $0) } ?? steerText
                    try record(Self.chunk("user_message_chunk", id: UUID().uuidString, text: stampedSteer),
                               in: sessionID, live: false)
                    emit(.reply(id, result: ["status": "steered"]))
                } else {
                    emit(.reply(id, result: ["status": "idle"]))
                }
            case "riptide/stageAttachments":
                let paths: [JSON] = (params["files"]?.array ?? []).compactMap { file in
                    guard let name = file["name"]?.string, let encoded = file["dataBase64"]?.string,
                          Data(base64Encoded: encoded) != nil else { return nil }
                    return .string("/fixture/attachments/\(name)")
                }
                emit(.reply(id, result: ["paths": .array(paths)]))
            case "session/prompt":
                guard turns[sessionID] == nil, let index = index(of: sessionID),
                      let blocks = params["prompt"]?.array, !blocks.isEmpty else {
                    emit(.failure(id, code: -32602, message: "This conversation is unavailable or already working."))
                    return
                }
                let history = blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
                let text = blocks.first?["text"]?.string ?? ""
                if sessions[index].title == "Untitled chat" { sessions[index].title = String(text.prefix(48)) }
                let item = sessions.remove(at: index)
                sessions.insert(item, at: 0)
                let stampedHistory = localSender.map { SenderAttribution.stamp(history, sender: $0) } ?? history
                try record(Self.chunk("user_message_chunk", id: UUID().uuidString, text: stampedHistory), in: sessionID, live: false)
                if let purchaseApproval = PurchaseApprovalSubmission.parse(text) {
                    let toolID = UUID().uuidString
                    let reply = [
                        "Order placed at \(purchaseApproval.merchant) (#\(purchaseApproval.verificationCode)) for \(purchaseApproval.totalDisplay). Confirmation is on its way."
                    ]
                    turns[sessionID] = Turn(id: id, toolID: toolID, response: reply)
                    runPurchaseCompletionTurn(in: sessionID, id: id, toolID: toolID, response: reply)
                    return
                }
                let toolID = UUID().uuidString
                try record([
                    "sessionUpdate": "tool_call", "toolCallId": .string(toolID),
                    "title": pairingDemo ? "mcp.riptide_pairing.request_agent_pairing" : "Review context",
                    "status": "pending"
                ], in: sessionID)
                turns[sessionID] = Turn(id: id, toolID: toolID, response: shoppingDemo ? Self.shoppingApprovalCompletion : Self.response(to: text))
                prepare(in: sessionID, id: id, needsApproval: shoppingDemo || text.localizedCaseInsensitiveContains("approval"))
            default:
                emit(.failure(id, code: -32601, message: "Unsupported fixture method."))
            }
        } catch {
            emit(.failure(id, code: -32603, message: "Could not save the demo conversation."))
        }
    }

    private func runPurchaseCompletionTurn(in sessionID: String, id: JSON, toolID: String, response: [String]) {
        let thinkingDelay: Duration = pace >= .milliseconds(100) ? .seconds(4.2) : pace
        let executionDelay: Duration = pace >= .milliseconds(100) ? .seconds(2.8) : pace
        turns[sessionID]?.work = Task { [weak self, thinkingDelay, executionDelay, pace] in
            do { try await Task.sleep(for: thinkingDelay) } catch { return }
            guard let self else { return }
            guard await self.startPurchaseExecutionTool(toolID: toolID, in: sessionID, id: id) else { return }
            do { try await Task.sleep(for: executionDelay) } catch { return }
            await self.finishPurchaseExecutionTool(in: sessionID, id: id)
            let messageID = UUID().uuidString
            for chunk in response {
                do { try await Task.sleep(for: pace) } catch { return }
                guard await self.append(chunk, messageID: messageID, in: sessionID, id: id) else { return }
            }
            await self.complete(sessionID, id: id)
        }
    }

    private func startPurchaseExecutionTool(toolID: String, in sessionID: String, id: JSON) -> Bool {
        guard let turn = turns[sessionID], turn.id == id else { return false }
        do {
            try record([
                "sessionUpdate": "tool_call",
                "toolCallId": .string(toolID),
                "title": "mcp.riptide_hermes_browser.execute_approved_purchase",
                "status": "in_progress"
            ], in: sessionID)
            return true
        } catch {
            fail(sessionID)
            return false
        }
    }

    private func finishPurchaseExecutionTool(in sessionID: String, id: JSON) {
        purchaseMandateStatus = "consumed"
        guard let turn = turns[sessionID], turn.id == id else { return }
        _ = try? recordTool(turn, status: "completed", in: sessionID)
    }

    private func prepare(in sessionID: String, id: JSON, needsApproval: Bool) {
        turns[sessionID]?.work = Task { [weak self, pace] in
            do { try await Task.sleep(for: pace) } catch { return }
            await self?.begin(in: sessionID, id: id, needsApproval: needsApproval)
        }
    }

    private func begin(in sessionID: String, id: JSON, needsApproval: Bool) {
        guard let turn = turns[sessionID], turn.id == id else { return }
        if pairingDemo {
            requestPairing(in: sessionID, index: turn.pairingIndex)
        } else if shoppingDemo && needsApproval {
            purchaseMandateStatus = "pending"
            let approvalID = JSON.string("purchase-\(UUID().uuidString)")
            approvals[approvalID] = sessionID
            emit(.request("session/request_permission", id: approvalID, params: [
                "sessionId": .string(sessionID),
                "toolCall": [
                    "toolCallId": .string("clarify-purchase-\(UUID().uuidString)"),
                    "title": "Approve £34.99 purchase at Amazon UK"
                ],
                "options": .array([
                    ["optionId": "choice-0", "name": .string("Approve purchase: \(Self.fixtureMandateID)"), "kind": "allow_once"],
                    ["optionId": "skip", "name": "Skip", "kind": "reject_once"]
                ])
            ]))
        } else if needsApproval {
            let approvalID = JSON.string("permission-\(UUID().uuidString)")
            approvals[approvalID] = sessionID
            emit(.request("session/request_permission", id: approvalID, params: [
                "sessionId": .string(sessionID),
                "toolCall": ["toolCallId": .string(turn.toolID), "title": "Review sample context"],
                "options": .array([
                    ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                    ["optionId": "deny", "name": "Deny", "kind": "reject_once"]
                ])
            ]))
        } else {
            continueTurn(in: sessionID, allowed: true)
        }
    }

    private func requestPairing(in sessionID: String, index: Int) {
        let approvalID = JSON.string("pairing-\(UUID().uuidString)")
        approvals[approvalID] = sessionID
        emit(.request("session/request_permission", id: approvalID, params: [
            "sessionId": .string(sessionID),
            "toolCall": ["toolCallId": .string("clarify-\(UUID().uuidString)"), "title": "Connect agent to Riptide?"],
            "options": .array([
                ["optionId": "choice-0", "name": .string("Pair Hermes profile: \(Self.demoProfiles[index])"), "kind": "allow_once"],
                ["optionId": "skip", "name": "Skip", "kind": "reject_once"],
            ]),
        ]))
    }

    private func continuePairing(in sessionID: String) {
        guard let turn = turns[sessionID] else { return }
        let next = turn.pairingIndex + 1
        if next < Self.demoProfiles.count {
            turns[sessionID]?.pairingIndex = next
            requestPairing(in: sessionID, index: next)
        } else {
            complete(sessionID, id: turn.id)
        }
    }

    private func continueTurn(in sessionID: String, allowed: Bool) {
        guard let turn = turns[sessionID] else { return }
        let id = turn.id
        if !allowed {
            do {
                try recordTool(turn, status: "failed", in: sessionID)
                try record(Self.chunk("agent_message_chunk", id: UUID().uuidString,
                                      text: "I skipped the sample action. Nothing was run."), in: sessionID)
                finish(sessionID, reason: "end_turn")
            } catch { fail(sessionID) }
            return
        }
        do { try recordTool(turn, status: "in_progress", in: sessionID) }
        catch { fail(sessionID); return }
        if progressDemo {
            let id = UUID().uuidString
            stream(Self.chunk("agent_message_chunk", id: id, text: "Checking the saved settings."), in: sessionID)
            stream(Self.chunk("agent_message_chunk", id: id, text: "Checking the saved settings.", progress: true),
                   in: sessionID)
        }
        turns[sessionID]?.work = Task { [weak self, pace, progressDemo, compactionDemo] in
            if progressDemo {
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            }
            if compactionDemo {
                let compactionID = UUID().uuidString
                let start = Int(Date.now.timeIntervalSince1970 * 1_000)
                await self?.reportCompaction(compactionID, start: start, end: nil, in: sessionID)
                do { try await Task.sleep(for: .seconds(7)) } catch { return }
                guard let self else { return }
                await self.reportCompaction(compactionID, start: start, end: start + 7_000, in: sessionID)
            }
            let messageID = UUID().uuidString
            for text in turn.response {
                do { try await Task.sleep(for: pace) } catch { return }
                guard await self?.append(text, messageID: messageID, in: sessionID, id: id) == true else { return }
            }
            await self?.complete(sessionID, id: id)
        }
    }

    private static func response(to text: String) -> [String] {
        if let submission = ActionCardSubmission.parse(text) {
            if let edited = submission.submittedText {
                return [
                    "Saved **\(submission.actionLabel)** for `\(submission.cardID)` with your updated copy:\n\n> \(edited)"
                ]
            }
            return [
                "Confirmed **\(submission.actionLabel)** for `\(submission.cardID)`. Everything is queued."
            ]
        }
        if text.localizedCaseInsensitiveContains("Agent Signet MCP") {
            return [
                "Connected to **github/personal** via Agent Signet MCP. ",
                "I inspected the failed deploy webhook on `skyerus/riptide` and re-enabled it — latest delivery returned **200 OK**."
            ]
        }
        if text.localizedCaseInsensitiveContains("streaming demo") { return longStreamChunks }
        if text.localizedCaseInsensitiveContains("tables demo") { return tableChunks }
        if text.localizedCaseInsensitiveContains("formatting demo") { return richContentChunks }
        if text.localizedCaseInsensitiveContains("sources demo") { return sourceChunks }
        if text.localizedCaseInsensitiveContains("blockquote demo") { return blockQuoteChunks }
        return [
            "Here’s a quick rundown of the demo workspace.\n\n",
            "| Area | Sta",
            "tus |\n| --- | --- |\n| Main chat | Ready |\n",
            "| Other chats | Saved separately |\n\n",
            "You can come back to this conversation whenever you need it."
        ]
    }

    private static let shoppingWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "shopping-user-1",
              text: "Find a compact coffee maker under £50 I can travel with."),
        chunk("agent_message_chunk", id: "shopping-assistant-1", text: """
            Here are three well-reviewed compact brewers in stock under £50:

            ```shopping
            {
              "title": "Compact coffee makers under £50",
              "items": [
                {
                  "id": "aeropress",
                  "title": "AeroPress Original Coffee Maker",
                  "price": "£34.99",
                  "merchant": "Amazon UK",
                  "summary": "Fast immersion brewer with smooth, grit-free cups and 100 paper micro-filters.",
                  "url": "https://example.com/aeropress-original",
                  "image_url": "https://images.unsplash.com/photo-1514432324607-a09d9b4aefdd?auto=format&fit=crop&w=640&q=80",
                  "badge": "Best pick",
                  "variant": "Clear · 100 filters",
                  "rating": "4.8 ★ (21.4k)"
                },
                {
                  "id": "v60-ceramic",
                  "title": "Hario V60 Ceramic 02 Dripper",
                  "price": "£19.50",
                  "merchant": "John Lewis",
                  "summary": "Classic ribbed ceramic pour-over cone for bright, clean single-cup brews.",
                  "url": "https://example.com/hario-v60-02",
                  "image_url": "https://images.unsplash.com/photo-1495474472287-4d71bcdd2085?auto=format&fit=crop&w=640&q=80",
                  "badge": "Best value",
                  "variant": "White · Size 02",
                  "rating": "4.9 ★ (4.2k)"
                },
                {
                  "id": "bialetti-moka",
                  "title": "Bialetti Moka Express 3-Cup",
                  "price": "£32.00",
                  "merchant": "Selfridges",
                  "summary": "Iconic octagonal aluminium stovetop maker for rich espresso-style coffee.",
                  "url": "https://example.com/bialetti-moka-3cup",
                  "variant": "Silver · 3-cup",
                  "rating": "4.7 ★ (18.9k)"
                }
              ]
            }
            ```

            Tap any card to inspect the listing in-app, or tap **Buy** and I’ll stop at checkout for your approval.
            """)
    ]

    private static let inlinePurchaseWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "inline-purchase-user-1",
              text: "Buy the AeroPress Original Coffee Maker from Amazon UK."),
        chunk("agent_message_chunk", id: "inline-purchase-assistant-1", text: """
            Ready to place your order: £34.99 at Amazon UK. Tap Approve below.

            ```purchase-approval
            {"mandate_id": "\(fixtureMandateID)"}
            ```
            """)
    ]

    private static let cronMandateWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "cron-mandate-user-1",
              text: "Check if I need to give your crons Signet permissions."),
        chunk("agent_message_chunk", id: "cron-mandate-assistant-1", text: """
            I checked my scheduled jobs against `signet.cron_mandates()`. **Morning GitHub & Gmail briefing** doesn’t have a sealed mandate yet, so any write actions during unattended runs will be blocked. Review and seal it below:

            ```signet-cron-mandate
            {
              "agent_id": "hermes",
              "job_id": "job_morning_brief",
              "name": "Morning GitHub & Gmail briefing",
              "schedule": "Weekdays at 08:30",
              "max_writes_per_run": 15,
              "allowed_tools": [
                "google-gmail/studio:create_draft",
                "github/personal:add_issue_comment",
                "slack/workspace:post_message"
              ],
              "instruction": "Draft concise morning triage replies in Gmail, post PR review reminders on GitHub, and send the daily digest to #briefings. Never send emails directly, merge PRs, or delete records.",
              "reason": "Needed so unattended weekday runs can post the digest and save triage drafts under Alignment Judge oversight."
            }
            ```
            """)
    ]

    private static let signetOAuthWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "signet-oauth-user-1",
              text: "Check the failed deploy webhook on GitHub and re-enable it."),
        chunk("agent_message_chunk", id: "signet-oauth-assistant-1", text: """
            GitHub isn’t connected to your **Agent Signet** MCP vault yet. Sign in once below and I’ll inspect the repository webhooks immediately—your credentials stay encrypted inside Signet.

            ```signet-connect
            {"integration": "github", "instance": "personal", "reason": "Inspect repository webhooks and pull requests via Agent Signet MCP"}
            ```
            """)
    ]

    private static func fixtureSignetProviderName(_ id: String) -> String {
        switch id {
        case "github": "GitHub"
        case "google-workspace": "Google Workspace"
        case "google-gmail": "Gmail"
        case "google-colab": "Google Colab"
        case "slack": "Slack"
        case "linear": "Linear"
        case "freeagent": "FreeAgent"
        default: id.capitalized
        }
    }

    private static func fixtureSignetDefaultScopes(_ id: String) -> String {
        switch id {
        case "github": "repo read:user"
        case "google-workspace":
            "https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/documents https://www.googleapis.com/auth/spreadsheets https://www.googleapis.com/auth/presentations https://www.googleapis.com/auth/calendar https://www.googleapis.com/auth/tasks https://www.googleapis.com/auth/userinfo.email"
        case "google-gmail":
            "https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/gmail.send https://www.googleapis.com/auth/gmail.settings.basic"
        case "google-drive":
            "https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/userinfo.email"
        case "google-calendar":
            "https://www.googleapis.com/auth/calendar https://www.googleapis.com/auth/userinfo.email"
        case "google-colab":
            "https://www.googleapis.com/auth/colaboratory https://www.googleapis.com/auth/userinfo.email"
        case "slack": "channels:read chat:write users:read"
        case "linear": "read write"
        default: ""
        }
    }

    private static func fixtureSignetScopeArray(_ id: String) -> [JSON] {
        SignetScopeCatalog.parseScopes(fixtureSignetDefaultScopes(id)).map { .string($0) }
    }

    private func fixtureSignetCronMandateJSON(_ m: (id: String, agentID: String, jobID: String, name: String, instruction: String, allowedTools: [String], maxWritesPerRun: Int, enabled: Bool)) -> JSON {
        [
            "id": .string(m.id),
            "agentId": .string(m.agentID),
            "jobId": .string(m.jobID),
            "name": .string(m.name),
            "instruction": .string(m.instruction),
            "allowedTools": .array(m.allowedTools.map { .string($0) }),
            "maxWritesPerRun": .integer(m.maxWritesPerRun),
            "enabled": .boolean(m.enabled),
            "sealed": .boolean(true),
            "sealValid": .boolean(true),
            "sealStatus": .string(m.enabled ? "valid" : "disabled"),
            "sealKeyId": .string("own_ios_fixture"),
            "expired": .boolean(false),
        ]
    }

    private func fixtureSignetAgentJSON(_ agent: (id: String, name: String, grants: [(integration: String, instance: String)])) -> JSON {
        [
            "id": .string(agent.id),
            "name": .string(agent.name),
            "description": .string(""),
            "grants": .array(agent.grants.map { ["integration": .string($0.integration), "instance": .string($0.instance)] }),
            "escalationMode": .string("conversational_deny"),
            "enforceLease": .boolean(true),
            "revoked": .boolean(false),
        ]
    }

    private static func fixtureSignetClientPreview(integrationID: String, clientKey: String) -> String {
        for client in fixtureSignetAvailableClients(integrationID, configured: true) {
            if client["id"]?.string == clientKey {
                return client["clientIdPreview"]?.string ?? ""
            }
        }
        return ""
    }

    private static func fixtureSignetAvailableClients(_ id: String, configured: Bool) -> [JSON] {
        guard configured else { return [] }
        if id.hasPrefix("google-") {
            var clients: [JSON] = [
                [
                    "id": .string("vault:google-workspace-personal"),
                    "label": .string("Personal Google Workspace (personal)"),
                    "source": .string("vault_account"),
                    "clientIdPreview": .string("1111111111…googleuser.com"),
                    "instanceHint": .string("personal"),
                ],
                [
                    "id": .string("vault:google-workspace-sable-house"),
                    "label": .string("Sable House Workspace (sable-house)"),
                    "source": .string("vault_account"),
                    "clientIdPreview": .string("2222222222…googleuser.com"),
                    "instanceHint": .string("sable-house"),
                ],
            ]
            if id == "google-gmail" {
                clients.append([
                    "id": .string("vault:gmail-studio"),
                    "label": .string("Studio Gmail (studio)"),
                    "source": .string("vault_account"),
                    "clientIdPreview": .string("8515126104…rcontent.com"),
                    "instanceHint": .string("studio"),
                ])
            }
            return clients
        }
        return [
            [
                "id": .string("saved:\(id)"),
                "label": .string("Saved \(fixtureSignetProviderName(id)) app"),
                "source": .string("saved_client"),
                "clientIdPreview": .string("oauth_client_\(id)"),
                "instanceHint": .string(""),
            ]
        ]
    }

    private func fixtureSignetStatus() -> JSON {
        let catalog: [(id: String, name: String, desc: String, scopes: String)] = [
            ("github", "GitHub", "Repositories, pull requests, issues, and deploy webhooks via MCP.", Self.fixtureSignetDefaultScopes("github")),
            ("google-workspace", "Google Workspace", "Drive, Docs, Sheets, Calendar, and Tasks via Agent Signet MCP.", Self.fixtureSignetDefaultScopes("google-workspace")),
            ("google-gmail", "Gmail", "Read, draft, and send email through Signet’s guarded Gmail MCP.", Self.fixtureSignetDefaultScopes("google-gmail")),
            ("google-drive", "Google Drive", "Search, read, and upload Drive files through Agent Signet MCP.", Self.fixtureSignetDefaultScopes("google-drive")),
            ("google-calendar", "Google Calendar", "Inspect schedules and manage events through Agent Signet MCP.", Self.fixtureSignetDefaultScopes("google-calendar")),
            ("google-colab", "Google Colab", "Provision GPU/TPU runtimes and execute Python via official Colab MCP.", Self.fixtureSignetDefaultScopes("google-colab")),
            ("slack", "Slack", "Read channels and send guarded Slack messages via MCP.", Self.fixtureSignetDefaultScopes("slack")),
            ("linear", "Linear", "Track issues, projects, and cycles via Agent Signet MCP.", Self.fixtureSignetDefaultScopes("linear")),
            ("freeagent", "FreeAgent", "Invoices, bills, and bank transactions via MCP.", ""),
        ]
        let providersJSON: [JSON] = catalog.map { item in
            let configured = signetSavedOAuthClients.contains(item.id)
            let connected: [JSON] = signetConnectedUpstreams
                .filter { $0.integrationID == item.id }
                .map { inst in
                    [
                        "upstreamId": .string("\(inst.integrationID)/\(inst.instanceID)"),
                        "integrationId": .string(inst.integrationID),
                        "instanceId": .string(inst.instanceID),
                        "accountId": .string(inst.accountID),
                        "label": .string(inst.label),
                        "transport": .string("http"),
                        "url": .string(inst.url),
                        "authType": .string(inst.authType),
                        "scopes": .array(Self.fixtureSignetScopeArray(inst.integrationID)),
                        "oauthClientKey": .string(inst.oauthClientKey),
                        "clientIdPreview": .string(inst.clientIDPreview),
                    ]
                }
            return [
                "id": .string(item.id),
                "name": .string(item.name),
                "description": .string(item.desc),
                "defaultScopes": .string(item.scopes),
                "configured": .boolean(configured),
                "credentialSource": .string(configured ? "saved_client" : ""),
                "availableClients": .array(Self.fixtureSignetAvailableClients(item.id, configured: configured)),
                "connectedInstances": .array(connected)
            ]
        }
        let accountsJSON: [JSON] = signetConnectedUpstreams.map { inst in
            [
                "accountId": .string(inst.accountID),
                "provider": .string(inst.integrationID),
                "label": .string(inst.label),
                "authType": .string(inst.authType),
                "upstreams": .array([.string("\(inst.integrationID)/\(inst.instanceID)")])
            ]
        }
        return [
            "ok": .boolean(true),
            "hubOnline": .boolean(true),
            "providers": .array(providersJSON),
            "accounts": .array(accountsJSON)
        ]
    }

    private func fixtureSignetOverview() -> JSON {
        let status = fixtureSignetStatus()
        let fullCatalog: [(id: String, name: String, desc: String, cat: String, oauth: Bool, token: Bool, tokenLabel: String, authType: String, scopes: String)] = [
            ("github", "GitHub", "Repositories, pull requests, issues, and deploy webhooks via MCP.", "developer", true, true, "Personal Access Token", "bearer", Self.fixtureSignetDefaultScopes("github")),
            ("google-workspace", "Google Workspace", "Drive, Docs, Sheets, Calendar, and Tasks via Agent Signet MCP.", "productivity", true, false, "Access Token", "oauth2", Self.fixtureSignetDefaultScopes("google-workspace")),
            ("google-gmail", "Gmail", "Read, draft, and send email through Signet’s guarded Gmail MCP.", "communication", true, false, "Access Token", "oauth2", Self.fixtureSignetDefaultScopes("google-gmail")),
            ("google-drive", "Google Drive", "Search, read, and upload Drive files through Agent Signet MCP.", "productivity", true, false, "Access Token", "oauth2", Self.fixtureSignetDefaultScopes("google-drive")),
            ("google-calendar", "Google Calendar", "Inspect schedules and manage events through Agent Signet MCP.", "productivity", true, false, "Access Token", "oauth2", Self.fixtureSignetDefaultScopes("google-calendar")),
            ("google-colab", "Google Colab", "Provision GPU/TPU runtimes and execute Python via official Colab MCP.", "developer", true, false, "Access Token", "oauth2", Self.fixtureSignetDefaultScopes("google-colab")),
            ("slack", "Slack", "Read channels and send guarded Slack messages via MCP.", "communication", true, true, "Bot Token", "oauth2", Self.fixtureSignetDefaultScopes("slack")),
            ("linear", "Linear", "Track issues, projects, and cycles via Agent Signet MCP.", "developer", true, true, "API Key", "oauth2", Self.fixtureSignetDefaultScopes("linear")),
            ("freeagent", "FreeAgent", "Invoices, bills, and bank transactions via MCP.", "finance", true, false, "Access Token", "oauth2", ""),
            ("elevenlabs", "ElevenLabs", "Studio text-to-speech voiceovers and voice catalog via MCP.", "media", false, true, "API Key", "api_key", ""),
            ("netlify", "Netlify", "Sites, deploys, forms, and environment variables via MCP.", "hosting", false, true, "Personal Access Token", "bearer", ""),
            ("supabase", "Supabase", "Postgres databases, migrations, and edge functions via MCP.", "databases", false, true, "Access Token", "bearer", ""),
        ]
        let catalogJSON: [JSON] = fullCatalog.map { item in
            let configured = item.oauth && signetSavedOAuthClients.contains(item.id)
            let connected: [JSON] = signetConnectedUpstreams
                .filter { $0.integrationID == item.id }
                .map { inst in
                    [
                        "upstreamId": .string("\(inst.integrationID)/\(inst.instanceID)"),
                        "integrationId": .string(inst.integrationID),
                        "instanceId": .string(inst.instanceID),
                        "accountId": .string(inst.accountID),
                        "label": .string(inst.label),
                        "transport": .string("http"),
                        "url": .string(inst.url),
                        "authType": .string(inst.authType),
                        "scopes": .array(Self.fixtureSignetScopeArray(inst.integrationID)),
                        "oauthClientKey": .string(inst.oauthClientKey),
                        "clientIdPreview": .string(inst.clientIDPreview),
                    ]
                }
            return [
                "id": .string(item.id),
                "name": .string(item.name),
                "description": .string(item.desc),
                "category": .string(item.cat),
                "supportsOAuth": .boolean(item.oauth),
                "oauthConfigured": .boolean(configured),
                "oauthCredentialSource": .string(configured ? "saved_client" : ""),
                "availableClients": .array(Self.fixtureSignetAvailableClients(item.id, configured: configured)),
                "defaultScopes": .string(item.scopes),
                "supportsToken": .boolean(item.token),
                "tokenLabel": .string(item.tokenLabel),
                "authType": .string(item.authType),
                "defaultTransport": .string("http"),
                "defaultUrl": .string(""),
                "connectedInstances": .array(connected),
            ]
        }
        let upstreamsJSON: [JSON] = signetConnectedUpstreams.map { inst in
            [
                "upstreamId": .string("\(inst.integrationID)/\(inst.instanceID)"),
                "integrationId": .string(inst.integrationID),
                "instanceId": .string(inst.instanceID),
                "accountId": .string(inst.accountID),
                "label": .string(inst.label),
                "transport": .string("http"),
                "url": .string(inst.url),
                "authType": .string(inst.authType),
                "scopes": .array(Self.fixtureSignetScopeArray(inst.integrationID)),
                "oauthClientKey": .string(inst.oauthClientKey),
                "clientIdPreview": .string(inst.clientIDPreview),
            ]
        }
        return [
            "ok": .boolean(true),
            "hubOnline": .boolean(true),
            "health": [
                "status": .string("ok"),
                "integrations": .integer(fullCatalog.count),
                "accounts": .integer(signetConnectedUpstreams.count),
                "upstreams": .integer(signetConnectedUpstreams.count),
                "agents": .integer(signetAgents.count),
                "pendingEscalations": .integer(0),
            ],
            "catalog": .array(catalogJSON),
            "providers": status["providers"] ?? .array([]),
            "accounts": status["accounts"] ?? .array([]),
            "upstreams": .array(upstreamsJSON),
            "agents": .array(signetAgents.map(fixtureSignetAgentJSON)),
            "cronMandates": .array(signetCronMandates.map(fixtureSignetCronMandateJSON)),
            "ownerKeys": [
                "ownerPolicyLockActive": .boolean(!signetOwnerKeys.isEmpty),
                "passkeyCredentialIds": .array([]),
                "keys": .array(signetOwnerKeys.map { k in
                    [
                        "id": .string(k.id),
                        "label": .string(k.label),
                        "pubkeyHex": .string(k.pubkeyHex),
                        "credentialId": .string(""),
                        "keyType": .string(k.keyType),
                        "active": .boolean(true),
                    ]
                }),
            ],
            "judge": [
                "provider": .string(signetJudgeProvider),
                "model": .string(signetJudgeModel),
                "baseUrl": .string(""),
                "timeoutSeconds": .number(15),
                "availableProviders": .array([
                    ["id": .string("agy-cli"), "name": .string("Antigravity CLI"), "available": .boolean(true), "defaultModel": .string("gemini-4-hydrogen-low")],
                    ["id": .string("openai"), "name": .string("OpenAI"), "available": .boolean(true), "defaultModel": .string("gpt-5-mini")],
                    ["id": .string("heuristic"), "name": .string("Local Heuristic"), "available": .boolean(true), "defaultModel": .string("rules-v1")],
                ]),
            ],
            "escalations": .array([]),
            "audit": .array([
                [
                    "id": .string("aud-1"),
                    "agentId": .string("hermes"),
                    "action": .string("tool_call"),
                    "target": .string("google-workspace/sable-house:drive_search"),
                    "decision": .string("allow"),
                    "reason": .string("Read-only Drive search aligned with user request"),
                    "createdAt": .number(Date.now.timeIntervalSince1970 - 90),
                ]
            ]),
        ]
    }

    private static let multiUserWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "multi-user-1",
              text: SenderAttribution.stamp(
                  "Can you draft three carousel hooks for tomorrow’s studio launch post?",
                  sender: "Eric"
              )),
        chunk("agent_message_chunk", id: "multi-assistant-1", text: """
            Here are three tight openers for tomorrow’s drop:

            1. **Built for quiet focus.** One studio system, zero template noise.
            2. **Design that holds up at 2x zoom.** How we stripped the homepage down to signal.
            3. **Before & after the rebrand.** Four details that changed conversion overnight.

            Let me know which angle you both want to run with and I’ll draft slides 2–5.
            """),
        chunk("user_message_chunk", id: "multi-user-2",
              text: SenderAttribution.stamp(
                  "Love #2 — let’s lead with the obsidian hero crop and tighten the subline.",
                  sender: "Skye"
              )),
        chunk("user_message_chunk", id: "multi-user-3",
              text: SenderAttribution.stamp(
                  "Agreed on #2. Can we also point the final slide CTA straight to the case study?",
                  sender: "Eric"
              )),
        chunk("agent_message_chunk", id: "multi-assistant-2", text: """
            Locked in **#2** with both notes:

            - **Slide 1:** Obsidian hero crop + *“Design that holds up at 2x zoom.”*
            - **Slides 2–4:** Typography, motion craft, and responsive grid breakdown.
            - **Slide 5 CTA:** Direct link to the full case study.

            Ready to queue for 9:00 AM GMT once you give the nod.
            """)
    ]

    private static let actionCardWelcomeUpdates: [JSON] = [
        chunk("agent_message_chunk", id: "action-card-assistant-1", text: """
            Two items are ready in your queue:

            ```action-card
            {
              "card_id": "card_changelog_brief",
              "kind": "review",
              "title": "v2.4 release notes",
              "subtitle": "Ready to publish",
              "badge": "GitHub",
              "body": "Summarises signed webhooks, faster reconnects, and multi-user attribution.",
              "metadata": [
                { "label": "Repo", "value": "acme/core" },
                { "label": "Tag", "value": "v2.4.0" }
              ]
            }
            ```

            ```action-card
            {
              "card_id": "card_launch_post",
              "kind": "approval",
              "title": "Launch thread opener",
              "subtitle": "Scheduled · Tomorrow 09:00 GMT",
              "badge": "X Feed",
              "body": "Ready for tomorrow’s drop. Approve to schedule or edit inline.",
              "metadata": [
                { "label": "Channel", "value": "@sablehouse" },
                { "label": "Window", "value": "09:00 GMT" }
              ],
              "media": [
                {
                  "label": "Preview asset",
                  "url": "https://example.com/posts/launch-01"
                }
              ],
              "editable_text": {
                "label": "Post copy",
                "value": "Design that holds up at 2x zoom. We stripped the homepage down to signal.",
                "placeholder": "Edit post copy…"
              },
              "actions": [
                { "id": "approve_schedule", "label": "Approve & Schedule", "style": "primary" },
                { "id": "edit", "label": "Edit", "style": "secondary", "collects_input": true, "input_placeholder": "Revise post copy…" },
                { "id": "post_now", "label": "Post now", "style": "secondary" },
                { "id": "skip", "label": "Skip", "style": "destructive" }
              ]
            }
            ```
            """),
        chunk("user_message_chunk", id: "action-card-eric-approval",
              text: SenderAttribution.stamp(
                  ActionCardSubmission(
                      cardID: "card_changelog_brief",
                      actionID: "approve",
                      actionLabel: "Approve"
                  ).formattedPrompt(),
                  sender: "Eric"
              )),
        chunk("agent_message_chunk", id: "action-card-assistant-2",
              text: "Locked in **v2.4 release notes** from Eric’s approval. Waiting on your call for **Launch thread opener**.")
    ]

    private static let actionCardRecoveryWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "action-card-recovery-user-1",
              text: SenderAttribution.stamp(
                  "Invoice Sam for the Northwind website. Include the one-time fee and a year of hosting. Show me the amount before you send.",
                  sender: "Skye"
              )),
        chunk("agent_message_chunk", id: "action-card-recovery-assistant-1", text: """
            Here is the breakdown for **Northwind Studio** based on the signed agreement — nothing has been created or sent yet:

            ```action-card
            {
              "card_id": "card_invoice_006",
              "kind": "approval",
              "title": "Review Invoice 006 before sending to Sam",
              "subtitle": "Northwind website + 1 year hosting · £7,146.67",
              "badge": "£7,146.67 total",

            Nothing has been created or sent yet. Based on the signed **Website Agreement**, the total for **Northwind** (one-time build + 12 months hosting) is **£7,146.67**.

            ```action-card
            {
              "card_id": "card_invoice_006",
              "kind": "approval",
              "title": "Review Invoice 006 before sending to Sam",
              "subtitle": "Northwind website + 1 year hosting · £7,146.67",
              "badge": "£7,146.67 total",
              "body": "**Proposed Invoice `006` (not yet created or sent)**\\n\\n- **Website design & development:** **£6,666.67**\\n- **12 months UI + CMS hosting:** **£480.00** *(12 × £40/mo)*\\n- **Total due:** **£7,146.67** *(no VAT; 7-day terms)*",
              "metadata": [
                { "label": "Recipient", "value": "Sam Rivera (sam@northwind.example)" },
                { "label": "Contact", "value": "Northwind Media Ltd" },
                { "label": "Development Fee", "value": "£6,666.67" },
                { "label": "12-Month Hosting", "value": "£480.00" },
                { "label": "Total", "value": "£7,146.67 (GBP, no VAT)" }
              ],
              "actions": [
                { "id": "approve_send", "label": "Approve & Send Invoice 006", "style": "primary" },
                { "id": "edit_details", "label": "Change Details", "style": "secondary", "collects_input": true, "input_placeholder": "Adjust billing entity or line items…" },
                { "id": "cancel", "label": "Cancel", "style": "destructive" }
              ]
            }
            ```
            """)
    ]

    private static let nativeDemoWelcomeUpdates: [JSON] = [
        chunk("agent_message_chunk", id: "native-demo-assistant-1", text: """
            Built the wave emblem particle demo (5-layer SVG, H.264 MP4 render, and interactive 60fps HTML5 canvas):

            ```demo
            {
              "demo_id": "demo_wave_emblem",
              "title": "Wave Emblem Particle Demo",
              "subtitle": "5-layer SVG · 60fps Canvas · H.264",
              "badge": "Live",
              "items": [
                {
                  "id": "interactive",
                  "kind": "html",
                  "label": "Interactive",
                  "asset_id": "\(FixtureDemoMedia.interactiveAssetID.uuidString.lowercased())",
                  "mime_type": "text/html",
                  "sha256": "\(FixtureDemoMedia.asset(for: FixtureDemoMedia.interactiveAssetID)?.sha256 ?? "")",
                  "aspect_ratio": 1.0,
                  "height": 340
                },
                {
                  "id": "video",
                  "kind": "video",
                  "label": "Video",
                  "asset_id": "\(FixtureDemoMedia.videoAssetID.uuidString.lowercased())",
                  "mime_type": "video/mp4",
                  "sha256": "\(FixtureDemoMedia.asset(for: FixtureDemoMedia.videoAssetID)?.sha256 ?? "")",
                  "aspect_ratio": 1.0,
                  "loop": true
                },
                {
                  "id": "svg",
                  "kind": "svg",
                  "label": "SVG",
                  "asset_id": "\(FixtureDemoMedia.svgAssetID.uuidString.lowercased())",
                  "mime_type": "image/svg+xml",
                  "sha256": "\(FixtureDemoMedia.asset(for: FixtureDemoMedia.svgAssetID)?.sha256 ?? "")",
                  "aspect_ratio": 1.0,
                  "height": 300
                }
              ]
            }
            ```
            """)
    ]

    private static let shoppingApprovalCompletion = [
        "Order placed at Amazon UK (#7F4C-29A1). Confirmation is on its way."
    ]

    private func fixturePurchaseMandate(mandateID: String) -> JSON {
        let now = Date.now
        var mandate: [String: JSON] = [
            "mandateId": .string(mandateID),
            "mandateSha256": .string(Self.fixtureMandateSHA256),
            "verificationCode": .string(Self.fixtureVerificationCode),
            "status": .string(purchaseMandateStatus),
            "merchant": "Amazon UK",
            "groundedUrl": "https://www.amazon.co.uk/gp/buy/spc/handlers/display.html",
            "groundedOrigin": "https://www.amazon.co.uk",
            "items": .array([
                [
                    "title": "AeroPress Original Coffee Maker",
                    "quantity": .integer(1),
                    "unitPrice": "£34.99",
                    "variant": "Clear · 100 micro-filters"
                ]
            ]),
            "totalMinor": .integer(3499),
            "currency": "GBP",
            "totalDisplay": "£34.99",
            "shippingAddress": "221B Baker St, London NW1 6XE",
            "paymentMethod": "Visa •••• 4242",
            "createdAt": .number(now.timeIntervalSince1970),
            "expiresAt": .number(now.addingTimeInterval(180).timeIntervalSince1970)
        ]
        if let purchaseScreenshotBase64 {
            mandate["screenshotBase64"] = .string(purchaseScreenshotBase64)
            mandate["screenshotMimeType"] = "image/png"
        }
        return .object(mandate)
    }

    private static let tableChunks = [
        "Here are two ways to connect a workspace.\n\n",
        "| Option | Setup | Access |\n| --- | --- | --- |\n",
        "| Local app | Follow the setup guide to connect your workspace. | Each teammate signs in and approves access. |\n",
        "| Private link | Register the app once for your team. | Teammates open the link in their browser. |\n\n",
        "Here are the details for the private link.\n\n",
        "| Owner | Storage | Sign-in | Sharing | Follow-up |\n| --- | --- | --- | --- | --- |\n",
        "| Workspace admin | Local disk | Browser | Invite only | Check access after setup. |\n\n",
        "Table comparison complete."
    ]

    private static let richContentChunks = [
        "## Agent handoff\n\nThe **same turn** stays on your host.\n\n",
        "~~~mermaid\nflowchart TD\naccTitle: Agent handoff\naccDescr: Riptide watches Codex on the host.\n",
        "    A[Riptide] -->|watch| B[Codex]\n    B --> C[Host]\n~~",
        "~\n\n",
        "~~~swift\nstruct Turn {\n    let id: String\n",
        "    let message = \"Connected\"\n}\n~~~\n\n",
        "~~~diff\ndiff --git a/App.swift b/App.swift\n--- a/App.swift\n+++ b/App.swift\n",
        "@@ -4,2 +4,2 @@\n let turn = activeTurn\n- reconnect(to: turn)\n+ watch(turn)\n~~~\n\n",
        "Read the [example guide](https://example.com/guide) or visit https://example.org.\n\nFormatting demo complete."
    ]

    private static let sourceChunks = [
        "**One OAuth client is enough.** Each Gmail account grants access separately.[2][3]\n\n",
        "Enable the Gmail API for your Google Cloud project before requesting access.[7]\n\n",
        "**Sources:** [2] [Consent screen setup](https://accounts.example.com/consent) · ",
        "[3] [Test user settings](https://docs.example.org/test-users) · [7] [Gmail API overview](https://developers.example.net/gmail)"
    ]

    private static let blockQuoteChunks = [
        "**Ready-to-paste wording for the explanation box**\n\n",
        "*(Adjust the first line if your form asks for annual figures instead of monthly totals.)*\n\n",
        "> I rent a spare room in my home for £550 per month (£6,600 per year), which sits below the standard annual Rent a Room allowance.\n>\n",
        "> My latest monthly net pay is temporarily lower than usual because I started my current role recently and payroll is waiting for an updated tax code. Once updated, my ongoing net pay will return to the standard monthly amount.\n>\n",
        "> I am also listed as a director of two small dormant companies from which I currently draw £0 salary or dividends.\n"
    ]

    private static let longStreamChunks = (1...27).map { index in
        "## Update \(index)\n\nThe simulated agent is checking the next part of the workspace. "
        + "This paragraph adds new content without changing previous updates.\n\n"
    } + ["Long stream complete."]

    private func append(_ text: String, messageID: String, in sessionID: String, id: JSON) -> Bool {
        guard turns[sessionID]?.id == id else { return false }
        do {
            try record(Self.chunk("agent_message_chunk", id: messageID, text: text), in: sessionID)
            return true
        } catch {
            fail(sessionID)
            return false
        }
    }

    private func complete(_ sessionID: String, id: JSON) {
        guard let turn = turns[sessionID], turn.id == id else { return }
        do {
            try recordTool(turn, status: "completed", in: sessionID)
            finish(sessionID, reason: "end_turn")
        } catch { fail(sessionID) }
    }

    private func cancel(_ sessionID: String) {
        guard let turn = turns[sessionID] else { return }
        turn.work?.cancel()
        do {
            try recordTool(turn, status: "failed", in: sessionID)
            finish(sessionID, reason: "cancelled")
        } catch { fail(sessionID) }
    }

    private func removeTurn(_ sessionID: String) -> Turn? {
        approvals = approvals.filter { $0.value != sessionID }
        return turns.removeValue(forKey: sessionID)
    }

    private func finish(_ sessionID: String, reason: String, timedOut: Bool = false) {
        guard let turn = removeTurn(sessionID) else { return }
        if let index = index(of: sessionID) { reportUsage(for: sessions[index]) }
        if turn.id == .null {
            if timedOut {
                stream(["sessionUpdate": "session_info_update", "_meta": ["app.riptide.turnFailure": "timeout"]], in: sessionID)
            }
            reportObservedTurn(working: false, in: sessionID)
        } else {
            var result: [String: JSON] = ["stopReason": .string(reason)]
            if timedOut { result["_meta"] = ["app.riptide.turnFailure": "timeout"] }
            emit(.reply(turn.id, result: .object(result)))
        }
    }

    private func reportObservedTurn(working: Bool, in sessionID: String) {
        var metadata: [String: JSON] = ["app.riptide.turnWorking": .boolean(working)]
        if working { metadata["app.riptide.steerAdmissionId"] = .string(Self.observedAdmissionID) }
        stream(["sessionUpdate": "session_info_update", "_meta": .object(metadata)], in: sessionID)
    }

    private func reportCompaction(_ id: String, start: Int, end: Int?, in sessionID: String) {
        if antigravityDemo {
            var meta: [String: JSON] = ["startedAtMs": .integer(start)]
            if let end { meta["completedAtMs"] = .integer(end) }
            let update: JSON = [
                "sessionUpdate": "compaction_update",
                "compactionId": .string(id),
                "status": .string(end == nil ? "in_progress" : "completed"),
                "_meta": .object(meta)
            ]
            if end != nil { try? record(update, in: sessionID, live: false) }
            stream(update, in: sessionID)
            return
        }
        var item: [String: JSON] = [
            "type": "contextCompaction", "id": .string(id), "running": .boolean(end == nil), "startedAtMs": .integer(start)
        ]
        if let end {
            item["completedAtMs"] = .integer(end)
            try? record(Self.legacyCompaction(id: id), in: sessionID, live: false)
        }
        stream(["sessionUpdate": "session_info_update", "_meta": ["app.riptide.contextCompaction": .object(item)]],
               in: sessionID)
    }

    private func subscriptionUsagePayload(runtime: String?) -> JSON {
        let now = Date.now
        let formatter = ISO8601DateFormatter()
        let checkedAt = formatter.string(from: now)
        let isAntigravity = runtime == "antigravity_acp" || (runtime == nil && antigravityDemo)
        if isAntigravity {
            return [
                "providerName": "Antigravity",
                "planLabel": "Google AI Ultra",
                "checkedAt": .string(checkedAt),
                "windows": .array([
                    [
                        "id": "gemini-pro-5h",
                        "kind": "session",
                        "label": "Gemini Pro · 5h",
                        "group": "Gemini Pro",
                        "usedPercent": .number(28),
                        "windowDurationMins": .integer(300),
                        "resetsAt": .string(formatter.string(from: now.addingTimeInterval(2 * 3_600 + 18 * 60))),
                        "modelIds": .array(["gemini-4-neon", "gemini-3.1-pro"])
                    ],
                    [
                        "id": "gemini-pro-7d",
                        "kind": "weekly",
                        "label": "Gemini Pro · Weekly",
                        "group": "Gemini Pro",
                        "usedPercent": .number(41),
                        "windowDurationMins": .integer(10_080),
                        "resetsAt": .string(formatter.string(from: now.addingTimeInterval(4 * 86_400 + 5 * 3_600))),
                        "modelIds": .array(["gemini-4-neon", "gemini-3.1-pro"])
                    ],
                    [
                        "id": "gemini-flash-5h",
                        "kind": "session",
                        "label": "Gemini Flash · 5h",
                        "group": "Gemini Flash",
                        "usedPercent": .number(12),
                        "windowDurationMins": .integer(300),
                        "resetsAt": .string(formatter.string(from: now.addingTimeInterval(3 * 3_600 + 42 * 60))),
                        "modelIds": .array(["gemini-3-flash-preview", "gemini-3.6-flash"])
                    ],
                    [
                        "id": "claude-3p-5h",
                        "kind": "session",
                        "label": "Claude & GPT · 5h",
                        "group": "Partner Models",
                        "usedPercent": .number(82),
                        "windowDurationMins": .integer(300),
                        "resetsAt": .string(formatter.string(from: now.addingTimeInterval(48 * 60))),
                        "modelIds": .array(["claude-opus-4-6", "claude-sonnet-4-6"])
                    ],
                    [
                        "id": "claude-3p-7d",
                        "kind": "weekly",
                        "label": "Claude & GPT · Weekly",
                        "group": "Partner Models",
                        "usedPercent": .number(64),
                        "windowDurationMins": .integer(10_080),
                        "resetsAt": .string(formatter.string(from: now.addingTimeInterval(2 * 86_400 + 11 * 3_600))),
                        "modelIds": .array(["claude-opus-4-6", "claude-sonnet-4-6"])
                    ]
                ])
            ]
        }
        let isCodex = runtime == "codex_app_server" || mainSessionID == "demo-hermes-main"
        return [
            "providerName": .string(isCodex ? "Codex" : "OpenClaw"),
            "planLabel": .string(isCodex ? "ChatGPT Plus" : "Workspace Plan"),
            "checkedAt": .string(checkedAt),
            "windows": .array([
                [
                    "id": "codex:primary",
                    "kind": "session",
                    "label": "Session",
                    "usedPercent": .number(isCodex ? 32 : 22),
                    "windowDurationMins": .integer(300),
                    "resetsAt": .string(formatter.string(from: now.addingTimeInterval(2 * 3_600 + 25 * 60)))
                ],
                [
                    "id": "codex:secondary",
                    "kind": "weekly",
                    "label": "Weekly",
                    "usedPercent": .number(isCodex ? 12 : 9),
                    "windowDurationMins": .integer(10_080),
                    "resetsAt": .string(formatter.string(from: now.addingTimeInterval(4 * 86_400 + 9 * 3_600)))
                ]
            ])
        ]
    }

    private static func legacyCompaction(id: String) -> JSON {
        let text = #"[codex contextCompaction] {"type":"contextCompaction","id":"\#(id)","startedAtMs":1000,"completedAtMs":25000}"#
        return ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
    }

    private func fail(_ sessionID: String) {
        guard let turn = removeTurn(sessionID) else { return }
        emit(.failure(turn.id, code: -32603, message: "Could not save the demo conversation."))
    }

    private func recordTool(_ turn: Turn, status: String, in sessionID: String) throws {
        try record([
            "sessionUpdate": "tool_call_update", "toolCallId": .string(turn.toolID), "status": .string(status)
        ], in: sessionID)
    }

    private func record(_ update: JSON, in sessionID: String, live: Bool = true) throws {
        guard let index = index(of: sessionID) else { throw ACPError.malformedResponse }
        sessions[index].updates.append(update)
        do { try save() }
        catch { sessions[index].updates.removeLast(); throw error }
        if live { stream(update, in: sessionID) }
    }

    private func stream(_ update: JSON, in sessionID: String) {
        emit(.notification("session/update", params: ["sessionId": .string(sessionID), "update": update]))
    }

    private func emit(_ response: JSON) {
        if let data = try? JSONEncoder().encode(response) { output.yield(data) }
    }

    private func index(of sessionID: String) -> Int? {
        sessions.firstIndex { $0.id == sessionID }
    }

    private func save() throws {
        guard let file else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(sessions).write(to: file, options: .atomic)
    }

    private func configuration(_ session: SavedSession) -> JSON {
        if antigravityDemo {
            let activeRuntime = session.runtime ?? "antigravity_acp"
            let runtimeOption: JSON = [
                "id": "execution_runtime", "name": "Execution runtime", "category": "other", "type": "select",
                "currentValue": .string(activeRuntime),
                "options": .array([
                    ["value": "codex_app_server", "name": "Codex"],
                    ["value": "antigravity_acp", "name": "Google Antigravity"]
                ])
            ]
            if activeRuntime == "antigravity_acp" {
                let models: [JSON] = [
                    ["value": "gemini-4-neon", "name": "Gemini 4 Neon"],
                    ["value": "gemini-3.1-pro", "name": "Gemini 3.1 Pro"],
                    ["value": "gemini-3-flash-preview", "name": "Gemini 3 Flash"],
                    ["value": "claude-opus-4-6", "name": "Claude Opus 4.6"]
                ]
                let model = models.first { $0["value"]?.string == session.model }?["value"]?.string ?? "gemini-4-neon"
                let efforts: [JSON] = ["low", "medium", "high"].map { ["value": .string($0), "name": .string($0)] }
                return .array([
                    runtimeOption,
                    ["id": "antigravity_model", "name": "Model", "category": "model", "type": "select",
                     "currentValue": .string(model), "options": .array(models)],
                    ["id": "antigravity_thought_level", "name": "Reasoning effort", "category": "thought_level", "type": "select",
                     "currentValue": .string(session.effort ?? "high"), "options": .array(efforts)]
                ])
            }
            let models: [JSON] = ["gpt-6.2-sol", "gpt-6.2-astra"].map { model in
                ["value": .string("openai-codex:\(model)"), "name": .string("ChatGPT or Codex Subscription · \(model)")]
            }
            let model = models.first { $0["value"]?.string == session.model }?["value"]?.string ?? "openai-codex:gpt-6.2-sol"
            let efforts: [JSON] = ["low", "medium", "high", "xhigh"].map { ["value": .string($0), "name": .string($0)] }
            return .array([
                runtimeOption,
                ["id": "model", "name": "Model", "category": "model", "type": "select",
                 "currentValue": .string(model), "options": .array(models)],
                ["id": "effort", "name": "Reasoning effort", "category": "thought_level", "type": "select",
                 "currentValue": .string(session.effort ?? "xhigh"), "options": .array(efforts)]
            ])
        }
        let hermes = mainSessionID == "demo-hermes-main"
        let models: [JSON] = hermes ? ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6.1-sol-900k"].map { model in
            ["value": .string("openai-codex:\(model)"), "name": .string("ChatGPT or Codex Subscription · \(model)")]
        } : [
            ["value": "atlas", "name": "Atlas", "description": "General-purpose demo model"],
            ["value": "atlas-mini", "name": "Atlas Mini", "description": "Lightweight demo model"]
        ]
        let model = models.first { $0["value"]?.string == session.model }?["value"]?.string
            ?? (hermes ? "openai-codex:gpt-6.2-sol" : "atlas")
        let effortValues = hermes ? ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
            : model == "atlas" ? ["low", "medium", "high"] : ["low", "medium"]
        let efforts: [JSON] = effortValues.map { ["value": .string($0), "name": .string($0)] }
        var options: [JSON] = [
            ["id": "model", "name": "Model", "category": "model", "type": "select",
             "currentValue": .string(model), "options": .array(models)],
            ["id": "effort", "name": "Reasoning effort", "category": "thought_level", "type": "select",
             "currentValue": .string(session.effort ?? (hermes ? "xhigh" : "medium")), "options": .array(efforts)]
        ]
        if hermes {
            options.append(["id": "service_tier", "name": "Service tier", "category": "other", "type": "select",
                            "currentValue": .string(session.serviceTier ?? "normal"), "options": .array([
                                ["value": "normal", "name": "Normal"], ["value": "fast", "name": "Fast"]
                            ])])
        }
        return .array(options)
    }

    private func reportUsage(for session: SavedSession) {
        let textBytes = session.updates.reduce(0) { total, update in
            total + (update["content"]?["text"]?.string?.utf8.count ?? 0)
        }
        let baseline = session.id == mainSessionID ? 28_400 : 1_600
        stream([
            "sessionUpdate": "usage_update",
            "used": .integer(baseline + textBytes / 4),
            "size": .integer(session.model == "atlas-mini" ? 64_000 : 128_000)
        ], in: session.id)
    }

    private static let longHistoryWelcomeUpdates: [JSON] = {
        var updates: [JSON] = []
        let mode = ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_LONG_HISTORY_MODE"] ?? "tall-top-short-bottom"
        if mode == "shrink-after-open" {
            for turn in 1...25 {
                updates.append(chunk("user_message_chunk", id: "sh-u-\(turn)", text: "Step \(turn)"))
                updates.append(chunk("agent_message_chunk", id: "sh-a-\(turn)", text: "Completed step \(turn) cleanly with zero errors across the cluster."))
            }
            updates.append(chunk("user_message_chunk", id: "sh-u-26", text: "Run the final check"))
            updates.append(chunk("agent_message_chunk", id: "sh-a-26", text: "Final checkpoint ready for launch."))
            if ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_SHRINK_PHASE"] != "2" {
                for pass in 1...14 {
                    let filler = (1...6).map {
                        "Working pass \(pass).\($0): scanning logs, verifying checkpoints, and inspecting cache state."
                    }.joined(separator: "\n\n")
                    updates.append(chunk("agent_message_chunk", id: "sh-p-\(pass)", text: filler))
                }
            }
            return updates
        }
        // Top-heavy transcript: tall early turns followed by many short turns so LazyVStack
        // initially overestimates total content height before collapsing to the real tail.
        for turn in 1...6 {
            updates.append(chunk("user_message_chunk", id: "ttsb-u-\(turn)", text: "Generate the complete subsystem specification for phase \(turn)."))
            let huge = (1...14).map {
                "### Phase \(turn).\($0)\n\nDetailed specification paragraph covering protocol framing, persistence guarantees, retry jitter, and UI state reconciliation across reconnect boundaries.\n"
            }.joined(separator: "\n")
            updates.append(chunk("agent_message_chunk", id: "ttsb-a-\(turn)", text: huge))
        }
        for turn in 7...60 {
            updates.append(chunk("user_message_chunk", id: "ttsb-u-\(turn)", text: "Ping \(turn)"))
            updates.append(chunk("agent_message_chunk", id: "ttsb-a-\(turn)", text: "Ack \(turn)."))
        }
        updates.append(chunk("user_message_chunk", id: "ttsb-u-61", text: "Ready to ship?"))
        updates.append(chunk("agent_message_chunk", id: "ttsb-a-61", text: "Final checkpoint ready for launch."))
        return updates
    }()

    private static let browserDemoWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "browser-demo-u1", text: "Check the failed deploy webhook on GitHub and re-enable it."),
        [
            "sessionUpdate": "tool_call",
            "toolCallId": "browser-demo-tc-1",
            "title": "cua_browser · navigate https://github.com/login",
            "kind": "cua_browser",
            "status": "completed",
        ],
        chunk(
            "agent_message_chunk",
            id: "browser-demo-a1",
            text: """
            GitHub is asking for a fresh sign-in on the VPS browser before I can open the repository webhooks. Sign in below, then tap **Done** or reply here and I’ll continue.

            ```action-card
            {
              "card_id": "browser_github_login",
              "kind": "browser",
              "title": "Sign in to GitHub",
              "subtitle": "Complete sign-in and 2FA so Hermes can check your webhooks",
              "url": "https://github.com/login",
              "actions": [
                {
                  "id": "open_browser",
                  "label": "Open Browser",
                  "style": "primary"
                }
              ]
            }
            ```
            """
        ),
    ]

    private static func chunk(_ kind: String, id: String, text: String, progress: Bool = false) -> JSON {
        var update: [String: JSON] = ["sessionUpdate": .string(kind), "messageId": .string(id),
                                      "content": ["type": "text", "text": .string(text)]]
        var metadata: [String: JSON] = ["app.riptide.messageTimestamp": .number(Date.now.timeIntervalSince1970)]
        if progress { metadata["app.riptide.assistantProgress"] = .boolean(true) }
        update["_meta"] = .object(metadata)
        return .object(update)
    }

    private func fixtureJobsPayload() -> JSON {
        let now = ISO8601DateFormatter().string(from: .now)
        return [
            "runtime": "hermes",
            "checkedAt": .string(now),
            "canMutate": .boolean(true),
            "canRunNow": .boolean(true),
            "jobs": .array(fixtureJobs),
        ]
    }

    private func mutateFixtureJob(jobID: String, action: String) -> JSON {
        let now = ISO8601DateFormatter().string(from: .now)
        guard let index = fixtureJobs.firstIndex(where: { $0["id"]?.string == jobID }) else {
            return [
                "ok": .boolean(false),
                "error": .string("Scheduled job not found."),
                "runtime": "hermes",
                "checkedAt": .string(now),
                "canMutate": .boolean(true),
                "canRunNow": .boolean(true),
                "jobs": .array(fixtureJobs),
            ]
        }
        switch action {
        case "pause":
            if case .object(var obj) = fixtureJobs[index] {
                obj["enabled"] = .boolean(false)
                obj["status"] = .string("paused")
                fixtureJobs[index] = .object(obj)
            }
        case "resume":
            if case .object(var obj) = fixtureJobs[index] {
                obj["enabled"] = .boolean(true)
                obj["status"] = .string("active")
                fixtureJobs[index] = .object(obj)
            }
        case "delete":
            fixtureJobs.remove(at: index)
        case "run":
            if case .object(var obj) = fixtureJobs[index] {
                obj["lastRunAt"] = .string(now)
                obj["lastStatus"] = .string("ok")
                fixtureJobs[index] = .object(obj)
            }
        default:
            return [
                "ok": .boolean(false),
                "error": .string("Unsupported action."),
                "runtime": "hermes",
                "checkedAt": .string(now),
                "canMutate": .boolean(true),
                "canRunNow": .boolean(true),
                "jobs": .array(fixtureJobs),
            ]
        }
        return [
            "ok": .boolean(true),
            "action": .string(action),
            "jobId": .string(jobID),
            "runtime": "hermes",
            "checkedAt": .string(now),
            "canMutate": .boolean(true),
            "canRunNow": .boolean(true),
            "jobs": .array(fixtureJobs),
        ]
    }

    private static func nextLondonMorning(hour: Int, minute: Int, weekdaysOnly: Bool = false) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        var next = calendar.nextDate(after: .now, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime)!
        while weekdaysOnly && calendar.isDateInWeekend(next) {
            next = calendar.date(byAdding: .day, value: 1, to: next)!
        }
        return ISO8601DateFormatter().string(from: next)
    }

    private static func defaultFixtureJobs(for targetID: String) -> [JSON] {
        let iso = ISO8601DateFormatter()
        let inFourHours = iso.string(from: Date.now.addingTimeInterval(4 * 3600 + 18 * 60))
        let inTwoHours = iso.string(from: Date.now.addingTimeInterval(2 * 3600 + 5 * 60))
        let threeHoursAgo = iso.string(from: Date.now.addingTimeInterval(-3 * 3600))
        let yesterday = iso.string(from: Date.now.addingTimeInterval(-22 * 3600))
        let lastWeek = iso.string(from: Date.now.addingTimeInterval(-6 * 86400))

        switch targetID {
        case "hermes", "antigravity":
            return [
                [
                    "id": "job_morning_brief",
                    "name": "Morning GitHub & Gmail briefing",
                    "prompt": "Check open **GitHub PRs** awaiting review, unread VIP **Gmail** threads, and **Slack** mentions from overnight.\n\n- Group blockers first\n- Include direct PR numbers and links",
                    "schedule": [
                        "kind": "cron",
                        "expr": "30 8 * * 1-5",
                        "display": "Weekdays at 08:30",
                        "timezone": "Europe/London",
                    ],
                    "status": "active",
                    "enabled": .boolean(true),
                    "nextRunAt": .string(nextLondonMorning(hour: 8, minute: 30, weekdaysOnly: true)),
                    "lastRunAt": .string(yesterday),
                    "lastStatus": "delivery_queued",
                    "lastOutputPreview": """
                    # Cron Job: Morning GitHub & Gmail briefing

                    **Job ID:** job_morning_brief
                    **Run Time:** 2026-12-13 08:30:04
                    **Mode:** agent

                    ---

                    ## Overnight Highlights

                    - **GitHub (`riptide`):** 2 PRs ready for review — `#214` (live audio latency) and `#215` (UI perf)
                    - **Gmail:** 1 client reply from Sarah requesting Q1 roadmap confirmation
                    - **Slack:** Zero urgent alerts

                    View full queue on [GitHub](https://github.com/skyerus/riptide/pulls).
                    """,
                    "deliver": "Main Chat",
                    "skills": .array(["github-ops", "gmail-triage"]),
                    "repeatCompleted": .integer(19),
                ],
                [
                    "id": "job_supabase_health",
                    "name": "Supabase latency & backup check",
                    "prompt": "Query database health metrics and verify the nightly Supabase backup completed cleanly. Only alert if p95 latency exceeds `180ms` or backup failed.",
                    "schedule": [
                        "kind": "interval",
                        "expr": "every 720m",
                        "display": "Every 720 minutes",
                        "timezone": "UTC",
                    ],
                    "status": "active",
                    "enabled": .boolean(true),
                    "nextRunAt": .string(inFourHours),
                    "lastRunAt": .string(threeHoursAgo),
                    "lastStatus": "delivery_queued",
                    "lastOutputPreview": """
                    # Cron Job: Supabase latency & backup check

                    **Job ID:** job_supabase_health
                    **Run Time:** 2026-12-13 14:22:49
                    **Mode:** no_agent (script)

                    ---

                    **Supabase check:** p95 `42ms` (target ≤ `180ms`), nightly backup verified at **03:04 UTC**.
                    """,
                    "deliver": "Bot-chat · default",
                    "deliverRaw": "bot-chat:default",
                    "noAgent": .boolean(true),
                    "script": "scripts/check_supabase.py",
                    "repeatCompleted": .integer(64),
                ],
                [
                    "id": "job_weekly_deps",
                    "name": "Weekly dependency audit",
                    "prompt": "Scan Swift Package and Python lockfiles for security advisories and open a draft summary.",
                    "schedule": [
                        "kind": "cron",
                        "expr": "0 10 * * 1",
                        "display": "Mondays at 10:00",
                        "timezone": "Europe/London",
                    ],
                    "status": "paused",
                    "enabled": .boolean(false),
                    "lastRunAt": .string(lastWeek),
                    "lastStatus": "ok",
                    "deliver": "Main Chat",
                    "repeatCompleted": .integer(4),
                ],
            ]
        case "openclaw":
            return [
                [
                    "id": "job_ci_watchdog",
                    "name": "CI & TestFlight build watchdog",
                    "prompt": "Check GitHub Actions on main and flag any failing workflow or stuck TestFlight upload.",
                    "schedule": [
                        "kind": "interval",
                        "expr": "every 2h",
                        "display": "Every 2 hours",
                        "timezone": "UTC",
                    ],
                    "status": "active",
                    "enabled": .boolean(true),
                    "nextRunAt": .string(inTwoHours),
                    "lastRunAt": .string(threeHoursAgo),
                    "lastStatus": "error",
                    "lastError": "GitHub Actions API returned 503 during transient outage.",
                    "deliver": "Main Chat",
                    "skills": .array(["ci-monitor"]),
                    "repeatCompleted": .integer(31),
                ],
            ]
        case "sable-socials":
            return [
                [
                    "id": "job_x_digest",
                    "name": "Daily X feed digest",
                    "prompt": "Review curated lists on X, shortlist 3 reply opportunities, and draft 1 studio update for review.",
                    "schedule": [
                        "kind": "cron",
                        "expr": "0 9 * * *",
                        "display": "Daily at 09:00",
                        "timezone": "Europe/London",
                    ],
                    "status": "active",
                    "enabled": .boolean(true),
                    "nextRunAt": .string(nextLondonMorning(hour: 9, minute: 0)),
                    "lastRunAt": .string(yesterday),
                    "lastStatus": "ok",
                    "lastOutputPreview": "Prepared 3 X reply drafts and 1 launch clip pitch.",
                    "deliver": "Main Chat",
                    "repeatCompleted": .integer(14),
                ],
            ]
        default:
            return []
        }
    }

    private static let jobsDemoWelcomeUpdates: [JSON] = [
        chunk("user_message_chunk", id: "jobs-demo-u1", text: "Set up a daily 9am briefing of open GitHub PRs and unread Gmail."),
        chunk(
            "agent_message_chunk",
            id: "jobs-demo-a1",
            text: """
            Scheduled your daily briefing.

            ```job-card
            {
              "job_id": "job_morning_brief",
              "action": "created",
              "name": "Morning GitHub & Gmail briefing",
              "schedule": "Daily at 09:00",
              "cron": "0 9 * * *",
              "timezone": "Europe/London",
              "status": "active",
              "deliver": "Main Chat",
              "next_run": "\(nextLondonMorning(hour: 9, minute: 0))",
              "prompt": "Check open GitHub PRs awaiting review and unread VIP Gmail threads from overnight. Send a concise bulleted summary.",
              "skills": ["github-ops", "gmail-triage"]
            }
            ```
            """
        ),
        chunk("user_message_chunk", id: "jobs-demo-u2", text: "Actually make that 8:30 on weekdays only, and include Slack mentions too."),
        chunk(
            "agent_message_chunk",
            id: "jobs-demo-a2",
            text: """
            Updated the schedule and instructions.

            ```job-card
            {
              "job_id": "job_morning_brief",
              "action": "updated",
              "name": "Morning GitHub & Gmail briefing",
              "schedule": "Weekdays at 08:30",
              "cron": "30 8 * * 1-5",
              "timezone": "Europe/London",
              "status": "active",
              "deliver": "Main Chat",
              "next_run": "\(nextLondonMorning(hour: 8, minute: 30, weekdaysOnly: true))",
              "prompt": "Check open GitHub PRs awaiting review, unread VIP Gmail threads, and Slack mentions from overnight. Send a concise bulleted summary.",
              "changes": [
                {
                  "field": "Schedule",
                  "before": "Daily at 09:00",
                  "after": "Weekdays at 08:30"
                },
                {
                  "field": "Prompt",
                  "before": "GitHub PRs + VIP Gmail",
                  "after": "GitHub PRs + VIP Gmail + Slack mentions"
                }
              ]
            }
            ```
            """
        ),
        chunk(
            "user_message_chunk",
            id: "jobs-demo-cron-1",
            text: """
            [Cronjob "Morning GitHub & Gmail briefing" output — scheduled job, not the user. Review it, act on anything that needs action, and summarize for the chat.]

            ## Overnight Highlights

            - **GitHub (`riptide`):** 2 PRs ready for review — `#214` (live audio latency) and `#215` (UI perf)
            - **Gmail:** 1 client reply from Sarah requesting Q1 roadmap confirmation
            - **Slack:** Zero urgent alerts
            """
        ),
        chunk(
            "agent_message_chunk",
            id: "jobs-demo-a3",
            text: "Morning briefing is in: **2 GitHub PRs** (`#214` and `#215`) are ready for review and **Sarah** replied on Gmail asking to confirm the Q1 roadmap. No urgent Slack alerts."
        ),
    ]
}
#endif

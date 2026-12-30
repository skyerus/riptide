import Foundation
import Testing
@testable import RiptideCore

struct AgentJobsTests {
    @Test func jobCardParsesCreatedAndEditedPayloads() {
        let createdJSON = """
        {
          "job_id": "cron_01",
          "action": "created",
          "name": "Morning GitHub triage",
          "schedule": "Weekdays at 09:00",
          "cron": "0 9 * * 1-5",
          "timezone": "Europe/London",
          "status": "active",
          "deliver": "Main Chat",
          "prompt": "Check open PRs and flag blockers.",
          "skills": ["github-ops"]
        }
        """
        let created = JobCard(jsonSource: createdJSON)
        #expect(created != nil)
        #expect(created?.jobID == "cron_01")
        #expect(created?.action == .created)
        #expect(created?.scheduleWithTimezone == "Weekdays at 9:00 AM · London")
        #expect(created?.cron == "0 9 * * 1-5")
        #expect(created?.skills == ["github-ops"])

        let editedJSON = """
        {
          "job_id": "cron_01",
          "action": "updated",
          "name": "Morning GitHub triage",
          "schedule": "Weekdays at 08:30",
          "cron": "30 8 * * 1-5",
          "changes": [
            {"field": "Schedule", "before": "Weekdays at 09:00", "after": "Weekdays at 08:30"}
          ]
        }
        """
        let edited = JobCard(jsonSource: editedJSON)
        #expect(edited?.action == .updated)
        #expect(edited?.changes.count == 1)
        #expect(edited?.changes.first?.before == "Weekdays at 09:00")
        #expect(edited?.changes.first?.after == "Weekdays at 08:30")

        #expect(JobCard(jsonSource: "{}") == nil)
        #expect(JobCard(jsonSource: "{\"name\":\"Missing schedule\"}") == nil)
    }

    @Test func rawSchedulesReadTheSameInRowsCardsAndEdits() {
        let examples = [
            "30 8 * * 1-5": "Weekdays at 8:30 AM",
            "0 9 * * *": "Every day at 9:00 AM",
            "0 10 * * 1": "Every Monday at 10:00 AM",
            "0 18 * * FRI": "Every Friday at 6:00 PM",
            "0 9 1 * *": "1st of every month at 9:00 AM",
            "*/15 * * * *": "Every 15 minutes",
            "0 */4 * * *": "Every 4 hours",
            "0 9 L * *": "Last day of every month at 9:00 AM",
            "0 9 * * MON#2": "2nd Monday of every month at 9:00 AM",
            "every 4h": "Every 4 hours",
            "every 720m": "Every 12 hours",
            "Every 720 minutes": "Every 12 hours",
            "every 60m": "Every hour",
            "every 1440m": "Every day",
            "every 90m": "Every 90 minutes",
            "in 30m": "Once in 30 minutes",
            "2027-01-04": "Once on January 4, 2027",
            "0 9 1 JAN,JUN *": "1st in January, June at 9:00 AM",
        ]
        for (raw, expected) in examples {
            #expect(AgentJobSchedule(display: raw).humanReadableSummary == expected)
            #expect(JobCard(id: "1", jobID: "1", name: "Briefing", schedule: raw).humanScheduleSummary == expected)
            #expect(AgentJobChangeField(field: "Schedule", before: raw, after: expected).beforeSummary == expected)
        }
    }

    @Test func overflowingAndOutOfRangeIntervalSchedulesDoNotTrap() {
        let hostileIntervals = [
            "every 100000000000000 weeks",
            "every 999999999999999999999999999 weeks",
            "every 5000000000 seconds",
            "every 0 minutes",
        ]
        for raw in hostileIntervals {
            let summary = AgentJobSchedule(kind: .interval, display: raw, expr: raw).humanReadableSummary
            #expect(summary == raw)
            #expect(JobCard(id: "1", jobID: "1", name: "Hostile", schedule: raw).humanScheduleSummary == raw)
        }
    }

    @Test func fixtureTransportListsAndMutatesScheduledJobs() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "demo-hermes-main", cwd: "/demo")
        let transport = try FixtureTransport(target: target, jobsDemo: true)
        let client = ACPClient(transport: transport)
        let model = await MainActor.run { AgentChatModel(target: target, client: client) }

        let initial = try await model.loadJobs()
        #expect(initial.supported == true)
        #expect(initial.jobs.count == 3)
        #expect(initial.activeCount == 2)

        let paused = try await model.mutateJob("job_morning_brief", action: .pause)
        #expect(paused.jobs.first(where: { $0.id == "job_morning_brief" })?.isPaused == true)
        #expect(paused.activeCount == 1)

        let resumed = try await model.mutateJob("job_morning_brief", action: .resume)
        #expect(resumed.jobs.first(where: { $0.id == "job_morning_brief" })?.isPaused == false)
        #expect(resumed.activeCount == 2)

        let deleted = try await model.mutateJob("job_weekly_deps", action: .delete)
        #expect(deleted.jobs.count == 2)
        #expect(deleted.jobs.contains(where: { $0.id == "job_weekly_deps" }) == false)
    }

    @Test func liveJobsChangedNotificationUpdatesModelAndAppendsCard() async throws {
        let transport = MockJobsTransport()
        let client = ACPClient(transport: transport)
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "s-1", cwd: "/proj")
        let model = await MainActor.run { AgentChatModel(target: target, client: client) }
        await model.showMain()

        let initial = try await model.loadJobs()
        #expect(initial.jobs.isEmpty)

        await transport.emitJobsChanged(
            jobs: [[
                "id": "job_live_1",
                "name": "Nightly Slack recap",
                "prompt": "Summarize key Slack threads.",
                "schedule": ["kind": "cron", "expr": "0 20 * * *", "display": "Daily at 20:00", "timezone": "UTC"],
                "status": "active",
                "enabled": .boolean(true),
            ]],
            events: [[
                "event": "created",
                "job": [
                    "id": "job_live_1",
                    "name": "Nightly Slack recap",
                    "prompt": "Summarize key Slack threads.",
                    "schedule": ["kind": "cron", "expr": "0 20 * * *", "display": "Daily at 20:00", "timezone": "UTC"],
                    "status": "active",
                    "enabled": .boolean(true),
                ],
                "changes": .array([]),
            ]]
        )

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let count = await MainActor.run { model.jobs.count }
            if count == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let jobs = await MainActor.run { model.jobs }
        #expect(jobs.count == 1)
        #expect(jobs.first?.name == "Nightly Slack recap")

        let hasLiveCard = await MainActor.run {
            model.selected.transcript.entries.contains { entry in
                if case .jobChange(let card) = entry.content {
                    return card.jobID == "job_live_1" && card.action == .created
                }
                return false
            }
        }
        #expect(hasLiveCard == true)
    }

    @Test func outputParserStripsHermesCronHeaderAndPreservesMarkdown() {
        let hermesRaw = """
        # Cron Job: Astrid & Miyu Diamond Solitaire 14k Price Watch

        **Job ID:** 5be1781e490b
        **Run Time:** 2026-12-13 14:22:49
        **Mode:** no_agent (script)

        ---

        ## Price Check

        Astrid & Miyu check: still **£350.00** (in stock, target ≤ £280.00).
        """
        let parsed = AgentJobOutput.parse(hermesRaw)
        #expect(parsed != nil)
        #expect(parsed?.body == "## Price Check\n\nAstrid & Miyu check: still **£350.00** (in stock, target ≤ £280.00).")
        #expect(parsed?.metadataValue(for: "Job ID") == "5be1781e490b")
        #expect(parsed?.metadataValue(for: "Mode") == "no_agent (script)")
        #expect(parsed?.extraMetadata.isEmpty == true)

        let normalMarkdown = "# Morning Summary\n\n- **PR #12** merged\n- Zero errors"
        let preserved = AgentJobOutput.parse(normalMarkdown)
        #expect(preserved?.body == normalMarkdown)
        #expect(preserved?.metadata.isEmpty == true)

        let frontmatter = "---\nstatus: ok\n---\nAll checks passed."
        #expect(AgentJobOutput.parse(frontmatter)?.body == "All checks passed.")
    }

    @Test func statusDeliveryAndExecutionModeLabelsReadCleanly() {
        let job = AgentJob(
            id: "5be1781e490b",
            name: "Price Watch",
            schedule: AgentJobSchedule(kind: .interval, display: "Every 720 minutes", expr: "every 720m"),
            lastStatus: "delivery_queued",
            lastOutputPreview: """
            # Cron Job: Price Watch

            **Job ID:** 5be1781e490b
            **Mode:** no_agent (script)

            ---

            Still £350.00.
            """,
            deliver: "Bot-chat · default",
            deliverRaw: "bot-chat:default"
        )
        #expect(job.schedule.humanReadableSummary == "Every 12 hours")
        #expect(job.lastStatusLabel == "Delivery queued")
        #expect(job.deliveryLabel == "Bot chat")
        #expect(job.executionModeLabel == "Script (no agent)")
        #expect(job.parsedLastOutput?.body == "Still £350.00.")

        #expect(AgentJob.formatDeliveryLabel("bot-chat:alerts") == "Bot chat · alerts")
        #expect(AgentJob.formatDeliveryLabel("local:main") == "Main Chat")
        #expect(AgentJob.formatDeliveryLabel("Telegram · default") == "Telegram")
    }

    @Test func cronInvocationParsesHermesOpenClawAndRiptideEnvelopes() {
        let hermesMessage = """
        [Cronjob "Astrid & Miyu Diamond Solitaire 14k Price Watch" output — scheduled job, not the user. Review it, act on anything that needs action, and summarize for the chat.]

        Astrid & Miyu Diamond Solitaire 14k check: still £350.00 (in stock, target ≤ £280.00) — 2026-12-13 19:02 UTC.
        """
        let hermes = CronInvocation.parse(hermesMessage)
        #expect(hermes != nil)
        #expect(hermes?.jobName == "Astrid & Miyu Diamond Solitaire 14k Price Watch")
        #expect(hermes?.jobID == nil)
        #expect(hermes?.kind == .output)
        #expect(hermes?.output == "Astrid & Miyu Diamond Solitaire 14k check: still £350.00 (in stock, target ≤ £280.00) — 2026-12-13 19:02 UTC.")
        #expect(hermes?.previewText.hasPrefix("Astrid & Miyu Diamond Solitaire 14k Price Watch: ") == true)

        let openClaw = CronInvocation.parse("[cron:job_ci_watchdog CI & TestFlight build watchdog] Check GitHub Actions on main.")
        #expect(openClaw?.jobID == "job_ci_watchdog")
        #expect(openClaw?.jobName == "CI & TestFlight build watchdog")
        #expect(openClaw?.kind == .triggered)
        #expect(openClaw?.output == "Check GitHub Actions on main.")

        let riptide = CronInvocation.parse("""
        [Riptide cron: id=job_morning_brief name="Morning Briefing" kind=output]

        # Cron Job: Morning Briefing

        **Job ID:** job_morning_brief
        **Mode:** no_agent (script)

        ---

        All checks passed.
        """)
        #expect(riptide?.jobID == "job_morning_brief")
        #expect(riptide?.jobName == "Morning Briefing")
        #expect(riptide?.kind == .output)
        #expect(riptide?.output == "All checks passed.")

        let bareTrigger = CronInvocation.parse("[Scheduled job \"Nightly backup\"]")
        #expect(bareTrigger?.jobName == "Nightly backup")
        #expect(bareTrigger?.output == nil)
        #expect(bareTrigger?.kind == .triggered)
        #expect(bareTrigger?.previewText == "Scheduled run · Nightly backup")

        // Ordinary user messages must never be parsed as cron invocations.
        #expect(CronInvocation.parse("Can you set up a cronjob to check prices every 12h?") == nil)
        #expect(CronInvocation.parse("[Note] Please review the cronjob output later.") == nil)
        #expect(CronInvocation.parse("[Cronjob \"Unclosed quote") == nil)
    }

    @Test func transcriptExcludesCronInvocationsFromReceiptsAndFormatsPreviews() {
        var transcript = Transcript()
        transcript.apply(.message(sessionID: "s-1", messageID: "u-1", role: .user, text: "[Riptide sender: Skye]\nSet up the check.", timestamp: nil))
        transcript.apply(.message(sessionID: "s-1", messageID: "a-1", role: .assistant, text: "Done.", timestamp: nil))
        transcript.apply(.message(
            sessionID: "s-1",
            messageID: "c-1",
            role: .user,
            text: """
            [Cronjob "Morning GitHub & Gmail briefing" output — scheduled job, not the user. Review it, act on anything that needs action, and summarize for the chat.]

            All checks green.
            """,
            timestamp: nil
        ))

        let cronEntry = transcript.entries.last
        #expect(cronEntry?.cronInvocation?.jobName == "Morning GitHub & Gmail briefing")
        #expect(cronEntry?.receipt == nil)
        #expect(transcript.latestLocalUserMessageID(localSender: "Skye") == transcript.entries[0].id)

        // A human-attributed message pasting a cron header remains a normal user message.
        transcript.apply(.message(
            sessionID: "s-1",
            messageID: "u-2",
            role: .user,
            text: "[Riptide sender: Skye]\n[Cronjob \"Quoted\" output — pasted by user]",
            timestamp: nil
        ))
        #expect(transcript.entries.last?.cronInvocation == nil)
        #expect(transcript.latestLocalUserMessageID(localSender: "Skye") == transcript.entries.last?.id)

        let preview = WorkspaceAttention.preview("""
        [Cronjob "Supabase health" output — scheduled job, not the user.]

        **p95 latency:** `42ms`
        """)
        #expect(preview == "Supabase health: p95 latency: 42ms")
    }
}

private actor MockJobsTransport: JSONMessageTransport {
    nonisolated let incoming: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    init() {
        (incoming, continuation) = AsyncThrowingStream.makeStream()
    }

    func send(_ message: Data) async throws {
        let packet = try JSONDecoder().decode(JSON.self, from: message)
        guard let method = packet["method"]?.string, let id = packet["id"] else { return }
        switch method {
        case "initialize":
            emit(.reply(id, result: [
                "protocolVersion": .integer(1),
                "agentCapabilities": [
                    "loadSession": .boolean(true),
                    "sessionCapabilities": ["list": [:]],
                    "_meta": ["riptide.app/jobs": .integer(1)],
                ],
            ]))
        case "session/list":
            emit(.reply(id, result: ["sessions": .array([["sessionId": "s-1", "title": "Main Chat", "cwd": "/proj"]])]))
        case "session/load":
            emit(.reply(id, result: [:]))
        case "_riptide/jobs/list":
            emit(.reply(id, result: ["runtime": "hermes", "canMutate": .boolean(true), "jobs": .array([])]))
        default:
            emit(.failure(id, code: -32601, message: "Unsupported"))
        }
    }

    func emitJobsChanged(jobs: [JSON], events: [JSON]) {
        emit([
            "jsonrpc": "2.0",
            "method": "_riptide/jobs/changed",
            "params": [
                "runtime": "hermes",
                "canMutate": .boolean(true),
                "jobs": .array(jobs),
                "events": .array(events),
            ],
        ])
    }

    private func emit(_ frame: JSON) {
        if let data = try? JSONEncoder().encode(frame) {
            continuation.yield(data)
        }
    }
}

import asyncio
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

HOST = Path(__file__).resolve().parent
if str(HOST) not in sys.path:
    sys.path.insert(0, str(HOST))

import agent_jobs
import riptide_ui_mcp
import ssh_acp


class AgentJobsUnitTest(unittest.TestCase):
    def test_describe_cron_expression(self):
        self.assertEqual(agent_jobs.describe_cron_expression("0 9 * * *"), "Every day at 9:00 AM")
        self.assertEqual(agent_jobs.describe_cron_expression("30 8 * * 1-5"), "Weekdays at 8:30 AM")
        self.assertEqual(agent_jobs.describe_cron_expression("0 10 * * 1"), "Every Monday at 10:00 AM")
        self.assertEqual(agent_jobs.describe_cron_expression("*/15 * * * *"), "Every 15 minutes")
        self.assertEqual(agent_jobs.describe_cron_expression("0 */2 * * *"), "Every 2 hours")
        self.assertEqual(agent_jobs.describe_cron_expression("0 9 1 * *"), "1st of every month at 9:00 AM")
        self.assertEqual(agent_jobs.describe_cron_expression("0 12 * * 0,6"), "Weekends at 12:00 PM")

    def test_schedule_wording_across_runtimes(self):
        examples = [
            ("0 18 * * FRI", "Every Friday at 6:00 PM"),
            ("0 9 * * SAT-SUN", "Weekends at 9:00 AM"),
            ("0 9 L * *", "Last day of every month at 9:00 AM"),
            ("0 9 * * MON#2", "2nd Monday of every month at 9:00 AM"),
            ("every 4h", "Every 4 hours"),
            ("every 720m", "Every 12 hours"),
            ("every 60m", "Every hour"),
            ("every 1440m", "Every day"),
            ("every 90m", "Every 90 minutes"),
            ("Every Friday after lunch", "Every Friday after lunch"),
            ("Weekdays at 8:30 AM", "Weekdays at 8:30 AM"),
            ("in 30m", "Once in 30 minutes"),
            ({"kind": "every", "everyMs": 14_400_000}, "Every 4 hours"),
            ({"kind": "at", "at": "2027-06-01T07:30:00Z", "tz": "Europe/London"}, "Once on Jun 1, 2027 at 8:30 AM"),
        ]
        for schedule, expected in examples:
            with self.subTest(schedule=schedule):
                self.assertEqual(agent_jobs._normalize_schedule(schedule, {})["display"], expected)

    def test_read_and_normalize_hermes_jobs_and_output_preview(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "profile"
            cron_dir = profile / "cron"
            out_dir = cron_dir / "output" / "job_abc123"
            out_dir.mkdir(parents=True)
            (out_dir / "2026-12-13.md").write_text("---\nstatus: ok\n---\nTop 3 GitHub PRs merged overnight.", encoding="utf-8")
            jobs_file = cron_dir / "jobs.json"
            jobs_file.write_text(json.dumps([
                {
                    "id": "job_abc123",
                    "name": "Morning GitHub digest",
                    "prompt": "Summarize merged PRs across watched repos.",
                    "schedule": {"kind": "cron", "expr": "0 9 * * 1-5", "tz": "Europe/London"},
                    "deliver": "local:main",
                    "skills": ["github-ops"],
                    "enabled": True,
                    "state": "scheduled",
                    "next_run_at": "2026-12-14T09:00:00Z",
                    "last_run_at": "2026-12-13T09:00:00Z",
                    "last_status": "ok",
                    "repeat": {"times": None, "completed": 7},
                },
                {"id": "../bad-id", "name": "Rejected"},
            ]), encoding="utf-8")

            jobs = agent_jobs.read_jobs_file(jobs_file, profile_home=profile)
            self.assertEqual(len(jobs), 1)
            job = jobs[0]
            self.assertEqual(job["id"], "job_abc123")
            self.assertEqual(job["name"], "Morning GitHub digest")
            self.assertEqual(job["schedule"]["display"], "Weekdays at 9:00 AM")
            self.assertEqual(job["schedule"]["expr"], "0 9 * * 1-5")
            self.assertEqual(job["schedule"]["timezone"], "Europe/London")
            self.assertEqual(job["deliver"], "Main Chat")
            self.assertEqual(job["status"], "active")
            self.assertEqual(job["repeatCompleted"], 7)
            self.assertEqual(job["lastOutputPreview"], "Top 3 GitHub PRs merged overnight.")

    def test_strips_hermes_cron_markdown_header_and_formats_delivery(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "profile"
            cron_dir = profile / "cron"
            out_dir = cron_dir / "output" / "5be1781e490b"
            out_dir.mkdir(parents=True)
            (out_dir / "2026-12-13.md").write_text(
                "# Cron Job: Price Watch\n\n"
                "**Job ID:** 5be1781e490b\n"
                "**Run Time:** 2026-12-13 14:22:49\n"
                "**Mode:** no_agent (script)\n\n"
                "---\n\n"
                "**Still £350.00** (in stock).",
                encoding="utf-8",
            )
            jobs_file = cron_dir / "jobs.json"
            jobs_file.write_text(json.dumps([
                {
                    "id": "5be1781e490b",
                    "name": "Price Watch",
                    "schedule": "every 720m",
                    "deliver": "bot-chat:default",
                    "enabled": True,
                    "no_agent": True,
                },
            ]), encoding="utf-8")

            jobs = agent_jobs.read_jobs_file(jobs_file, profile_home=profile)
            self.assertEqual(len(jobs), 1)
            self.assertEqual(jobs[0]["schedule"]["display"], "Every 12 hours")
            self.assertEqual(jobs[0]["deliver"], "Bot chat")
            self.assertEqual(jobs[0]["deliverRaw"], "bot-chat:default")
            self.assertEqual(jobs[0]["lastOutputPreview"], "**Still £350.00** (in stock).")
            self.assertEqual(agent_jobs._format_deliver("bot-chat:alerts"), ("Bot chat · alerts", "bot-chat:alerts"))

    def test_discover_adapters(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Hermes adapter via workspace parent state.db
            hermes_profile = root / "hermes-profile"
            hermes_ws = hermes_profile / "workspace"
            hermes_ws.mkdir(parents=True)
            (hermes_profile / "state.db").write_bytes(b"")
            cfg = agent_jobs.discover_jobs_config(workspace=str(hermes_ws), command=["/usr/local/bin/hermes", "acp"])
            self.assertIsNotNone(cfg)
            self.assertEqual(cfg.runtime, "hermes")
            self.assertEqual(cfg.jobs_file, hermes_profile.resolve() / "cron" / "jobs.json")

            # OpenClaw adapter
            oc_ws = root / "openclaw-ws"
            (oc_ws / ".openclaw" / "cron").mkdir(parents=True)
            oc_jobs = oc_ws / ".openclaw" / "cron" / "jobs.json"
            oc_jobs.write_text("[]", encoding="utf-8")
            oc_cfg = agent_jobs.discover_jobs_config(workspace=str(oc_ws), command=["/usr/bin/openclaw", "acp"])
            self.assertIsNotNone(oc_cfg)
            self.assertEqual(oc_cfg.runtime, "openclaw")
            self.assertEqual(oc_cfg.jobs_file, oc_jobs)

            # Generic explicit --jobs-file
            custom = root / "custom-jobs.json"
            custom.write_text("[]", encoding="utf-8")
            gen_cfg = agent_jobs.discover_jobs_config(jobs_file=custom)
            self.assertIsNotNone(gen_cfg)
            self.assertEqual(gen_cfg.runtime, "generic")

    def test_diff_jobs_created_updated_paused_removed_and_bookkeeping(self):
        base = {
            "id": "j1",
            "name": "Daily digest",
            "prompt": "Summarize Gmail inbox.",
            "schedule": {"kind": "cron", "expr": "0 9 * * *", "display": "Daily at 09:00", "timezone": "UTC"},
            "status": "active",
            "enabled": True,
            "deliver": "Main Chat",
            "nextRunAt": "2026-12-14T09:00:00Z",
        }
        # Created
        created = agent_jobs.diff_jobs([], [base])
        self.assertEqual(len(created), 1)
        self.assertEqual(created[0]["event"], "created")

        # Pure bookkeeping tick (only nextRunAt/lastRunAt changed) produces no diff event
        ticked = {**base, "nextRunAt": "2026-12-15T09:00:00Z", "lastRunAt": "2026-12-14T09:00:00Z"}
        self.assertEqual(agent_jobs.diff_jobs([base], [ticked]), [])

        # Updated schedule + prompt
        edited = {
            **base,
            "schedule": {"kind": "cron", "expr": "30 8 * * *", "display": "Daily at 08:30", "timezone": "Europe/London"},
            "prompt": "Summarize Gmail and Slack unread messages.",
        }
        updated = agent_jobs.diff_jobs([base], [edited])
        self.assertEqual(len(updated), 1)
        self.assertEqual(updated[0]["event"], "updated")
        fields = [c["field"] for c in updated[0]["changes"]]
        self.assertEqual(fields, ["Schedule", "Prompt"])
        self.assertEqual(updated[0]["changes"][0]["before"], "Every day at 9:00 AM · UTC")
        self.assertEqual(updated[0]["changes"][0]["after"], "Every day at 8:30 AM · London")

        # Paused & Resumed
        paused_job = {**base, "enabled": False, "status": "paused"}
        paused = agent_jobs.diff_jobs([base], [paused_job])
        self.assertEqual(paused[0]["event"], "paused")
        resumed = agent_jobs.diff_jobs([paused_job], [base])
        self.assertEqual(resumed[0]["event"], "resumed")

        # Removed
        removed = agent_jobs.diff_jobs([base], [])
        self.assertEqual(removed[0]["event"], "removed")

    def test_mutate_job_atomic_pause_resume_delete(self):
        with tempfile.TemporaryDirectory() as tmp:
            jobs_file = Path(tmp) / "jobs.json"
            jobs_file.write_text(json.dumps({"jobs": [
                {"id": "j1", "name": "Health ping", "schedule": "*/15 * * * *", "enabled": True, "state": "scheduled"},
            ]}), encoding="utf-8")
            cfg = agent_jobs.JobsConfig(runtime="generic", jobs_file=jobs_file)

            res = asyncio.run(agent_jobs.mutate_job(cfg, job_id="j1", action="pause"))
            self.assertTrue(res["ok"])
            self.assertEqual(res["jobs"][0]["status"], "paused")

            res = asyncio.run(agent_jobs.mutate_job(cfg, job_id="j1", action="resume"))
            self.assertTrue(res["ok"])
            self.assertEqual(res["jobs"][0]["status"], "active")

            bad = asyncio.run(agent_jobs.mutate_job(cfg, job_id="../evil", action="delete"))
            self.assertFalse(bad["ok"])

            res = asyncio.run(agent_jobs.mutate_job(cfg, job_id="j1", action="delete"))
            self.assertTrue(res["ok"])
            self.assertEqual(res["jobs"], [])

    def test_present_job_card_mcp_tool(self):
        created = riptide_ui_mcp.call_tool(
            "present_job_card",
            {
                "action": "created",
                "job_id": "cron_9am",
                "name": "Morning GitHub triage",
                "schedule": "0 9 * * 1-5",
                "timezone": "Europe/London",
                "prompt": "Check open PRs and flag anything awaiting review.",
                "deliver": "Main Chat",
            },
            None,
        )
        self.assertEqual(created["job_id"], "cron_9am")
        self.assertTrue(created["card_block"].startswith("```job-card\n"))
        payload = json.loads(created["card_block"].removeprefix("```job-card\n").removesuffix("\n```"))
        self.assertEqual(payload["schedule"], "Weekdays at 9:00 AM")
        self.assertEqual(payload["cron"], "0 9 * * 1-5")
        self.assertEqual(payload["status"], "active")

        edited = riptide_ui_mcp.call_tool(
            "present_job_card",
            {
                "action": "updated",
                "job_id": "cron_9am",
                "name": "Morning GitHub triage",
                "schedule": "Weekdays at 08:30",
                "cron": "30 8 * * 1-5",
                "changes": [
                    {"field": "Schedule", "before": "Weekdays at 09:00", "after": "Weekdays at 08:30"},
                ],
            },
            None,
        )
        self.assertNotIn("error", edited)
        edited_payload = json.loads(edited["card_block"].removeprefix("```job-card\n").removesuffix("\n```"))
        self.assertEqual(edited_payload["changes"][0]["field"], "Schedule")

        invalid = riptide_ui_mcp.call_tool("present_job_card", {"action": "bogus", "name": "X", "schedule": "Daily"}, None)
        self.assertIn("error", invalid)

    def test_sync_profile_jobs_guidance_idempotent(self):
        script_path = HOST / "deploy" / "sync-profile-jobs-guidance.py"
        spec = importlib.util.spec_from_file_location("sync_profile_jobs_guidance", script_path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "sable-socials"
            ws = profile / "workspace"
            ws.mkdir(parents=True)
            path1, changed1 = mod.sync_profile_home(profile)
            self.assertEqual(path1, ws / "AGENTS.md")
            self.assertTrue(changed1)
            self.assertIn("present_job_card", path1.read_text(encoding="utf-8"))
            _, changed2 = mod.sync_profile_home(profile)
            self.assertFalse(changed2)

    def test_h1_009_run_detaches_pipes_without_64kib_deadlock_and_reaps_timeout_kills_mutating(self):
        import os
        import time

        async def scenario():
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                jobs_file = root / "jobs.json"
                jobs_file.write_text("[]", encoding="utf-8")
                done_marker = root / "run-finished.txt"
                pid_file = root / "hang-pid.txt"

                fake_cli = root / "fake_hermes.py"
                fake_cli.write_text(
                    "import os, pathlib, sys, time\n"
                    "sub = sys.argv[2]\n"
                    "if sub == 'run':\n"
                    "    time.sleep(0.12)\n"
                    "    # Write >128 KiB to both stdout and stderr (would deadlock unread PIPE at 64 KiB)\n"
                    "    sys.stdout.write('O' * (130 * 1024))\n"
                    "    sys.stdout.flush()\n"
                    "    sys.stderr.write('E' * (130 * 1024))\n"
                    "    sys.stderr.flush()\n"
                    f"    pathlib.Path({str(done_marker)!r}).write_text('done', encoding='utf-8')\n"
                    "elif sub == 'pause':\n"
                    f"    pathlib.Path({str(pid_file)!r}).write_text(str(os.getpid()), encoding='utf-8')\n"
                    "    time.sleep(30)\n",
                    encoding="utf-8",
                )
                cfg = agent_jobs.JobsConfig(
                    runtime="hermes",
                    jobs_file=jobs_file,
                    cli_command=(sys.executable, str(fake_cli)),
                    can_mutate=True,
                    can_run_now=True,
                )

                orig_run_wait = agent_jobs._RUN_WAIT_SECONDS
                orig_cli_timeout = agent_jobs._CLI_TIMEOUT_SECONDS
                agent_jobs._RUN_WAIT_SECONDS = 0.05
                agent_jobs._CLI_TIMEOUT_SECONDS = 0.15
                try:
                    ok, err = await agent_jobs._run_hermes_cli(cfg, "run", "job_loud")
                    self.assertTrue(ok, err)
                    self.assertIsNone(err)
                    self.assertTrue(agent_jobs._BACKGROUND_REAPER_TASKS)
                    # Wait for background child + reaper task to complete without deadlocking at 64 KiB.
                    await asyncio.wait_for(
                        asyncio.gather(*list(agent_jobs._BACKGROUND_REAPER_TASKS)),
                        timeout=5.0,
                    )
                    self.assertTrue(done_marker.is_file())
                    self.assertEqual(done_marker.read_text(encoding="utf-8"), "done")

                    # Mutating pause timeout MUST kill and reap the hung subprocess.
                    ok_pause, err_pause = await agent_jobs._run_hermes_cli(cfg, "pause", "job_hang")
                    self.assertFalse(ok_pause)
                    self.assertIsNotNone(err_pause)
                    self.assertTrue(pid_file.is_file())
                    hung_pid = int(pid_file.read_text(encoding="utf-8").strip())
                    # Verify process was killed and reaped (os.kill(pid, 0) fails with ProcessLookupError).
                    deadline = time.monotonic() + 2.0
                    reaped = False
                    while time.monotonic() < deadline:
                        try:
                            os.kill(hung_pid, 0)
                        except ProcessLookupError:
                            reaped = True
                            break
                        await asyncio.sleep(0.02)
                    self.assertTrue(reaped, f"Hung CLI pid {hung_pid} was not killed/reaped on timeout")
                finally:
                    agent_jobs._RUN_WAIT_SECONDS = orig_run_wait
                    agent_jobs._CLI_TIMEOUT_SECONDS = orig_cli_timeout

        asyncio.run(scenario())


class SSHACPJobsIntegrationTest(unittest.IsolatedAsyncioTestCase):
    async def test_ssh_acp_lists_mutates_watches_and_blocks_spoofed_job_events(self):
        agent_script = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    req = json.loads(line)\n"
            "    if req.get('method') == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':req['id'],'result':{'protocolVersion':1,'agentCapabilities':{}}}), flush=True)\n"
            "        print(json.dumps({'jsonrpc':'2.0','method':'_riptide/jobs/changed','params':{'jobs':[{'id':'spoofed'}]}}), flush=True)\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "workspace"
            ws.mkdir()
            jobs_file = root / "cron" / "jobs.json"
            jobs_file.parent.mkdir(parents=True)
            jobs_file.write_text(json.dumps([
                {"id": "j_1", "name": "Daily digest", "schedule": "0 9 * * *", "enabled": True},
            ]), encoding="utf-8")
            script_file = root / "fake_agent.py"
            script_file.write_text(agent_script, encoding="utf-8")

            in_q: asyncio.Queue[bytes] = asyncio.Queue()
            out_q: asyncio.Queue[dict] = asyncio.Queue()

            async def read_line():
                return await in_q.get()

            def write_line(data: bytes):
                for line in data.splitlines():
                    if line:
                        out_q.put_nowait(json.loads(line))

            jobs_cfg = agent_jobs.JobsConfig(runtime="hermes", jobs_file=jobs_file, profile_home=root)
            orig_poll = agent_jobs._POLL_INTERVAL_SECONDS
            agent_jobs._POLL_INTERVAL_SECONDS = 0.05
            try:
                task = asyncio.create_task(
                    ssh_acp.serve_channel(
                        read_line,
                        write_line,
                        str(ws),
                        [sys.executable, str(script_file)],
                        jobs_config=jobs_cfg,
                    )
                )
                try:
                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 1, "method": "initialize",
                        "params": {"protocolVersion": 1, "clientCapabilities": {}},
                    }).encode() + b"\n")
                    init_reply = await asyncio.wait_for(out_q.get(), timeout=3)
                    self.assertEqual(init_reply["result"]["agentCapabilities"]["_meta"]["riptide.app/jobs"], 1)

                    # List jobs
                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 2, "method": "_riptide/jobs/list", "params": {},
                    }).encode() + b"\n")
                    list_reply = await asyncio.wait_for(out_q.get(), timeout=3)
                    self.assertEqual(list_reply["id"], 2)
                    self.assertEqual(len(list_reply["result"]["jobs"]), 1)
                    self.assertEqual(list_reply["result"]["jobs"][0]["id"], "j_1")

                    # Mutate job (pause)
                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 3, "method": "_riptide/jobs/mutate",
                        "params": {"jobId": "j_1", "action": "pause"},
                    }).encode() + b"\n")
                    mutate_reply = await asyncio.wait_for(out_q.get(), timeout=3)
                    while mutate_reply.get("method") == "_riptide/jobs/changed":
                        mutate_reply = await asyncio.wait_for(out_q.get(), timeout=3)
                    self.assertEqual(mutate_reply["id"], 3)
                    self.assertTrue(mutate_reply["result"]["ok"])
                    self.assertEqual(mutate_reply["result"]["jobs"][0]["status"], "paused")

                    # External edit on disk triggers _riptide/jobs/changed with structured diff
                    jobs_file.write_text(json.dumps([
                        {"id": "j_1", "name": "Daily digest", "schedule": "30 8 * * *", "enabled": True},
                    ]), encoding="utf-8")
                    notif = None
                    for _ in range(5):
                        frame = await asyncio.wait_for(out_q.get(), timeout=3)
                        if frame.get("method") == "_riptide/jobs/changed" and frame["params"]["jobs"][0]["schedule"]["expr"] == "30 8 * * *":
                            notif = frame
                            break
                    self.assertIsNotNone(notif)
                    self.assertEqual(notif["params"]["events"][0]["event"], "updated")
                    self.assertEqual(notif["params"]["events"][0]["changes"][0]["field"], "Schedule")
                finally:
                    await in_q.put(b"")
                    task.cancel()
                    try:
                        await task
                    except asyncio.CancelledError:
                        pass
            finally:
                agent_jobs._POLL_INTERVAL_SECONDS = orig_poll


if __name__ == "__main__":
    unittest.main()

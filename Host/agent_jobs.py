"""Cross-runtime scheduled jobs (crons, intervals, timers) reader, mutator, and watcher for Riptide.

Supports:
1. Hermes Agent profiles (`<profile_home>/cron/jobs.json`, plus native `hermes cron` CLI actions).
2. OpenClaw workspaces (`<workspace>/.openclaw/cron/jobs.json` or `~/.openclaw/cron/jobs.json`).
3. Generic JSON job stores (`--jobs-file <path>` or `<workspace>/.riptide/jobs.json`).
"""

from __future__ import annotations

import asyncio
from contextlib import suppress
from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import stat
import tempfile
from typing import Any

JOBS_LIST = "_riptide/jobs/list"
JOBS_MUTATE = "_riptide/jobs/mutate"
JOBS_CHANGED = "_riptide/jobs/changed"
JOBS_CAPABILITY = "riptide.app/jobs"

MUTATION_ACTIONS = frozenset({"pause", "resume", "delete", "run"})
_JOB_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$")
_MAX_JOBS_FILE_BYTES = 4 * 1024 * 1024
_MAX_JOBS_COUNT = 200
_MAX_OUTPUT_PREVIEW = 480
_POLL_INTERVAL_SECONDS = 0.75
_CLI_TIMEOUT_SECONDS = 15.0

_WEEKDAYS = {
    "0": "Sun",
    "7": "Sun",
    "1": "Mon",
    "2": "Tue",
    "3": "Wed",
    "4": "Thu",
    "5": "Fri",
    "6": "Sat",
    "sun": "Sun",
    "mon": "Mon",
    "tue": "Tue",
    "wed": "Wed",
    "thu": "Thu",
    "fri": "Fri",
    "sat": "Sat",
}

_WEEKDAYS_PLURAL = {
    "Sun": "Sundays",
    "Mon": "Mondays",
    "Tue": "Tuesdays",
    "Wed": "Wednesdays",
    "Thu": "Thursdays",
    "Fri": "Fridays",
    "Sat": "Saturdays",
}


@dataclass(frozen=True)
class JobsConfig:
    runtime: str
    jobs_file: Path
    profile_home: Path | None = None
    cli_command: tuple[str, ...] = ()
    can_mutate: bool = True
    can_run_now: bool = False

    @property
    def enabled(self) -> bool:
        return True


def _iso_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _clean_text(value: Any, max_len: int = 240, *, multiline: bool = False) -> str | None:
    if not isinstance(value, str):
        return None
    if multiline:
        text = value.replace("\r\n", "\n").replace("\r", "\n")
        text = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", text).strip()
    else:
        text = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", value)
        text = re.sub(r"[\r\n\t]+", " ", text).strip()
    if not text:
        return None
    return text[:max_len]


def _normalize_timestamp(value: Any) -> str | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0:
        seconds = value / 1000.0 if value > 10_000_000_000 else float(value)
        try:
            return datetime.fromtimestamp(seconds, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        except (OSError, OverflowError, ValueError):
            return None
    if isinstance(value, str):
        raw = value.strip()
        if not raw:
            return None
        try:
            parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
            return parsed.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        except ValueError:
            return raw[:64]
    return None


def _ordinal(day: int) -> str:
    if 11 <= (day % 100) <= 13:
        return f"{day}th"
    suffix = {1: "st", 2: "nd", 3: "rd"}.get(day % 10, "th")
    return f"{day}{suffix}"


def _format_hhmm(hour_str: str, minute_str: str) -> str | None:
    if not (hour_str.isdigit() and minute_str.isdigit()):
        return None
    hour, minute = int(hour_str), int(minute_str)
    if not (0 <= hour <= 23 and 0 <= minute <= 59):
        return None
    return f"{hour:02d}:{minute:02d}"


def describe_cron_expression(expr: str) -> str:
    """Turn a standard 5-field cron expression into concise human-readable text."""
    parts = expr.strip().split()
    if len(parts) != 5:
        return expr.strip()
    minute, hour, dom, month, dow = parts

    if minute == "*" and hour == "*" and dom == "*" and month == "*" and dow == "*":
        return "Every minute"
    if minute.startswith("*/") and hour == "*" and dom == "*" and month == "*" and dow == "*":
        step = minute[2:]
        if step.isdigit() and int(step) > 0:
            n = int(step)
            return "Every minute" if n == 1 else f"Every {n} minutes"
    if minute.isdigit() and hour == "*" and dom == "*" and month == "*" and dow == "*":
        m = int(minute)
        return "Every hour" if m == 0 else f"Hourly at :{m:02d}"
    if minute.isdigit() and hour.startswith("*/") and dom == "*" and month == "*" and dow == "*":
        step = hour[2:]
        if step.isdigit() and int(step) > 0:
            n = int(step)
            m = int(minute)
            base = "Every hour" if n == 1 else f"Every {n} hours"
            return base if m == 0 else f"{base} at :{m:02d}"

    hhmm = _format_hhmm(hour, minute)
    if hhmm is not None and month == "*":
        if dom == "*" and dow == "*":
            return f"Daily at {hhmm}"
        if dom == "*" and dow.lower() in ("1-5", "mon-fri"):
            return f"Weekdays at {hhmm}"
        if dom == "*" and dow.lower() in ("0,6", "6,0", "sat,sun", "sun,sat"):
            return f"Weekends at {hhmm}"
        if dom == "*":
            key = dow.lower()
            if key in _WEEKDAYS:
                return f"{_WEEKDAYS_PLURAL[_WEEKDAYS[key]]} at {hhmm}"
            if "," in key:
                days = [_WEEKDAYS.get(d.strip()) for d in key.split(",")]
                if all(days) and len(days) <= 4:
                    return f"{', '.join(days)} at {hhmm}"
        if dom.isdigit() and dow == "*":
            day_num = int(dom)
            if 1 <= day_num <= 31:
                return f"Monthly on the {_ordinal(day_num)} at {hhmm}"

    return expr.strip()


def _describe_interval(expr: str) -> str:
    cleaned = expr.strip()
    lower = cleaned.lower()
    if lower.startswith("every "):
        rest = cleaned[6:].strip()
        m = re.fullmatch(r"(\d+)\s*(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)", rest, re.IGNORECASE)
        if m:
            n = int(m.group(1))
            unit = m.group(2).lower()
            if unit.startswith("s"):
                return "Every second" if n == 1 else f"Every {n} seconds"
            if unit.startswith("m"):
                return "Every minute" if n == 1 else f"Every {n} minutes"
            if unit.startswith("h"):
                return "Every hour" if n == 1 else f"Every {n} hours"
            if unit.startswith("d"):
                return "Every day" if n == 1 else f"Every {n} days"
        return f"Every {rest}"
    m = re.fullmatch(r"(\d+)\s*(m|h|d|s)", lower)
    if m:
        return _describe_interval(f"every {m.group(1)}{m.group(2)}")
    return cleaned


def _normalize_schedule(raw_schedule: Any, raw_job: dict[str, Any]) -> dict[str, Any]:
    kind = "cron"
    expr = ""
    display = None
    tz = None

    if isinstance(raw_schedule, dict):
        raw_kind = _clean_text(raw_schedule.get("kind") or raw_schedule.get("type"), 32)
        if raw_kind:
            kind = raw_kind.lower()
        expr = (
            _clean_text(raw_schedule.get("expr") or raw_schedule.get("expression") or raw_schedule.get("cron") or raw_schedule.get("at"), 160)
            or ""
        )
        display = _clean_text(raw_schedule.get("display") or raw_schedule.get("human"), 160)
        tz = _clean_text(raw_schedule.get("tz") or raw_schedule.get("timezone"), 80)
        if not expr and isinstance(raw_schedule.get("every_seconds"), (int, float)):
            secs = int(raw_schedule["every_seconds"])
            kind = "interval"
            if secs >= 86400 and secs % 86400 == 0:
                expr = f"every {secs // 86400}d"
            elif secs >= 3600 and secs % 3600 == 0:
                expr = f"every {secs // 3600}h"
            elif secs >= 60 and secs % 60 == 0:
                expr = f"every {secs // 60}m"
            else:
                expr = f"every {secs}s"
    elif isinstance(raw_schedule, str):
        expr = _clean_text(raw_schedule, 160) or ""
        lower = expr.lower()
        if lower.startswith("every "):
            kind = "interval"
        elif "T" in expr and len(expr) >= 16:
            kind = "once"
        elif len(expr.split()) == 5:
            kind = "cron"
        else:
            kind = "delay"

    if tz is None:
        tz = _clean_text(raw_job.get("timezone") or raw_job.get("tz"), 80)

    if kind in ("at", "timestamp", "iso", "one_shot", "oneshot"):
        kind = "once"
    elif kind not in ("cron", "interval", "delay", "once"):
        kind = "cron" if len(expr.split()) == 5 else "interval"

    if not display or display == expr:
        if kind == "cron" and expr:
            display = describe_cron_expression(expr)
        elif kind == "interval" and expr:
            display = _describe_interval(expr)
        elif kind == "delay" and expr:
            display = f"Once in {expr}"
        elif kind == "once" and expr:
            ts = _normalize_timestamp(expr)
            display = f"Once · {ts}" if ts else f"Once · {expr}"
        else:
            display = expr or "Scheduled"

    result: dict[str, Any] = {
        "kind": kind,
        "display": display,
    }
    if expr:
        result["expr"] = expr
    if tz:
        result["timezone"] = tz
    return result


def _format_deliver(deliver: Any) -> tuple[str | None, str | None]:
    if not isinstance(deliver, str):
        return None, None
    raw = deliver.strip()
    if not raw:
        return None, None
    lower = raw.lower()
    if lower == "local" or lower.startswith("local:"):
        target = raw.split(":", 1)[1].strip() if ":" in raw else ""
        if not target or target.lower() == "main":
            return "Main Chat", raw
        return f"Chat · {target[:40]}", raw
    if lower == "origin":
        return "Origin chat", raw
    if ":" in raw:
        platform, dest = raw.split(":", 1)
        return f"{platform.strip().capitalize()} · {dest.strip()[:40]}", raw
    return raw[:80], raw


def _read_last_output_preview(profile_home: Path | None, job_id: str) -> str | None:
    if profile_home is None or not _JOB_ID_RE.fullmatch(job_id):
        return None
    output_dir = profile_home / "cron" / "output" / job_id
    try:
        if not output_dir.is_dir():
            return None
        files = sorted(
            (p for p in output_dir.iterdir() if p.is_file() and not p.is_symlink()),
            key=lambda p: p.stat().st_mtime_ns,
            reverse=True,
        )
        if not files:
            return None
        latest = files[0]
        with latest.open("rb") as handle:
            raw = handle.read(4096).decode("utf-8", errors="replace")
        # Strip optional markdown frontmatter if Hermes writes metadata headers
        if raw.startswith("---\n"):
            end = raw.find("\n---\n", 4)
            if end != -1:
                raw = raw[end + 5:]
        return _clean_text(raw, _MAX_OUTPUT_PREVIEW, multiline=True)
    except OSError:
        return None


def normalize_job(raw: dict[str, Any], *, profile_home: Path | None = None) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    raw_id = _clean_text(raw.get("id") or raw.get("job_id") or raw.get("jobId"), 128)
    if not raw_id or not _JOB_ID_RE.fullmatch(raw_id):
        return None

    name = _clean_text(raw.get("name") or raw.get("title"), 160)
    prompt = _clean_text(raw.get("prompt") or raw.get("instruction") or raw.get("message"), 4000, multiline=True)
    if not name:
        if prompt:
            first_line = prompt.splitlines()[0]
            name = first_line[:60] + ("…" if len(first_line) > 60 else "")
        else:
            name = f"Job {raw_id[:8]}"

    schedule = _normalize_schedule(raw.get("schedule") or raw.get("cron") or raw.get("expr"), raw)

    raw_state = _clean_text(raw.get("state") or raw.get("status"), 32)
    state_lower = (raw_state or "").lower()
    raw_enabled = raw.get("enabled")
    if isinstance(raw_enabled, bool):
        enabled = raw_enabled
    else:
        enabled = state_lower not in ("paused", "disabled", "completed", "done", "cancelled", "removed")

    if state_lower in ("completed", "done"):
        status = "completed"
    elif state_lower in ("blocked", "blocked_config", "error", "failed"):
        status = "error"
    elif not enabled or state_lower in ("paused", "disabled"):
        status = "paused"
    else:
        status = "active"

    last_status = _clean_text(raw.get("last_status") or raw.get("lastStatus"), 40)
    last_error = _clean_text(raw.get("last_error") or raw.get("lastError"), 400)
    if last_status and last_status.lower() in ("error", "failed", "timeout") and status == "active":
        # Keep active status (job is still scheduled), surface lastStatus for warning indicator
        pass

    deliver_display, deliver_raw = _format_deliver(raw.get("deliver") or raw.get("delivery"))
    skills = [
        s for s in (
            _clean_text(item, 80) for item in (raw.get("skills") if isinstance(raw.get("skills"), list) else [])
        )
        if s
    ][:12]

    repeat = raw.get("repeat") if isinstance(raw.get("repeat"), dict) else {}
    repeat_times = repeat.get("times") if isinstance(repeat.get("times"), int) and repeat.get("times") > 0 else None
    repeat_completed = repeat.get("completed") if isinstance(repeat.get("completed"), int) and repeat.get("completed") >= 0 else None

    output_preview = _clean_text(raw.get("last_output") or raw.get("lastOutputPreview"), _MAX_OUTPUT_PREVIEW, multiline=True)
    if output_preview is None:
        output_preview = _read_last_output_preview(profile_home, raw_id)

    job: dict[str, Any] = {
        "id": raw_id,
        "name": name,
        "schedule": schedule,
        "status": status,
        "enabled": enabled,
    }
    if prompt:
        job["prompt"] = prompt
    next_run = _normalize_timestamp(raw.get("next_run_at") or raw.get("nextRunAt"))
    if next_run:
        job["nextRunAt"] = next_run
    last_run = _normalize_timestamp(raw.get("last_run_at") or raw.get("lastRunAt"))
    if last_run:
        job["lastRunAt"] = last_run
    created_at = _normalize_timestamp(raw.get("created_at") or raw.get("createdAt"))
    if created_at:
        job["createdAt"] = created_at
    if last_status:
        job["lastStatus"] = last_status
    if last_error:
        job["lastError"] = last_error
    if output_preview:
        job["lastOutputPreview"] = output_preview
    if deliver_display:
        job["deliver"] = deliver_display
    if deliver_raw:
        job["deliverRaw"] = deliver_raw
    if skills:
        job["skills"] = skills
    model = _clean_text(raw.get("model"), 120)
    if model:
        job["model"] = model
    provider = _clean_text(raw.get("provider"), 80)
    if provider:
        job["provider"] = provider
    script = _clean_text(raw.get("script"), 200)
    if script:
        job["script"] = script
    if raw.get("no_agent") is True or raw.get("noAgent") is True:
        job["noAgent"] = True
    if repeat_times is not None:
        job["repeatTimes"] = repeat_times
    if repeat_completed is not None:
        job["repeatCompleted"] = repeat_completed
    workdir = _clean_text(raw.get("workdir"), 300)
    if workdir:
        job["workdir"] = workdir
    return job


def _extract_raw_jobs(payload: Any) -> list[dict[str, Any]]:
    if isinstance(payload, list):
        return [item for item in payload if isinstance(item, dict)]
    if isinstance(payload, dict):
        jobs = payload.get("jobs")
        if isinstance(jobs, list):
            return [item for item in jobs if isinstance(item, dict)]
    return []


def read_jobs_file(path: Path, *, profile_home: Path | None = None) -> list[dict[str, Any]]:
    try:
        info = path.stat()
        if not stat.S_ISREG(info.st_mode) or info.st_size > _MAX_JOBS_FILE_BYTES:
            return []
        raw_text = path.read_text(encoding="utf-8")
    except OSError:
        return []
    try:
        parsed = json.loads(raw_text)
    except ValueError:
        return []
    items = _extract_raw_jobs(parsed)
    normalized: list[dict[str, Any]] = []
    seen: set[str] = set()
    for entry in items[:_MAX_JOBS_COUNT]:
        job = normalize_job(entry, profile_home=profile_home)
        if job and job["id"] not in seen:
            seen.add(job["id"])
            normalized.append(job)
    return normalized


def _infer_hermes_home(workspace: str | None, hermes_screen_home: str | None) -> Path | None:
    if hermes_screen_home:
        candidate = Path(hermes_screen_home)
        if candidate.is_absolute() and candidate.is_dir():
            return candidate.resolve()
    if workspace:
        ws = Path(workspace)
        for candidate in (ws, ws.parent):
            if (candidate / "cron" / "jobs.json").is_file():
                return candidate.resolve()
            if (candidate / "state.db").is_file() or (candidate / "config.yaml").is_file():
                return candidate.resolve()
    return None


def _infer_hermes_cli(hermes_binary: str | None, command: list[str] | tuple[str, ...] | None) -> tuple[str, ...]:
    if hermes_binary and os.path.isabs(hermes_binary) and os.access(hermes_binary, os.X_OK):
        return (hermes_binary,)
    if command:
        first = str(command[0])
        if os.path.isabs(first) and "hermes" in Path(first).name.lower() and os.access(first, os.X_OK):
            return (first,)
    return ()


def discover_jobs_config(
    *,
    workspace: str | None = None,
    hermes_screen_home: str | None = None,
    hermes_binary: str | None = None,
    command: list[str] | tuple[str, ...] | None = None,
    jobs_file: Path | None = None,
) -> JobsConfig | None:
    """Resolve the active runtime adapter for reading/mutating this agent's scheduled jobs."""
    if jobs_file is not None:
        if not jobs_file.is_absolute():
            raise ValueError("An absolute path is required for --jobs-file.")
        return JobsConfig(
            runtime="generic",
            jobs_file=jobs_file,
            profile_home=jobs_file.parent.parent if jobs_file.parent.name == "cron" else jobs_file.parent,
            can_mutate=True,
            can_run_now=False,
        )

    cmd_text = " ".join(str(part) for part in (command or ())).lower()

    # 1. Hermes adapter
    hermes_home = _infer_hermes_home(workspace, hermes_screen_home)
    if hermes_home is not None and (
        hermes_screen_home is not None
        or "hermes" in cmd_text
        or (hermes_home / "cron" / "jobs.json").is_file()
        or (hermes_home / "state.db").is_file()
    ):
        cli = _infer_hermes_cli(hermes_binary, command)
        return JobsConfig(
            runtime="hermes",
            jobs_file=hermes_home / "cron" / "jobs.json",
            profile_home=hermes_home,
            cli_command=cli,
            can_mutate=True,
            can_run_now=bool(cli),
        )

    # 2. OpenClaw adapter
    if workspace:
        ws = Path(workspace)
        oc_local = ws / ".openclaw" / "cron" / "jobs.json"
        if oc_local.is_file() or "openclaw" in cmd_text:
            oc_file = oc_local if oc_local.is_file() else (Path.home() / ".openclaw" / "cron" / "jobs.json")
            return JobsConfig(
                runtime="openclaw",
                jobs_file=oc_file,
                profile_home=oc_file.parent.parent,
                can_mutate=True,
                can_run_now=False,
            )

        # 3. Generic workspace `.riptide/jobs.json`
        generic_file = ws / ".riptide" / "jobs.json"
        if generic_file.is_file():
            return JobsConfig(
                runtime="generic",
                jobs_file=generic_file,
                profile_home=ws,
                can_mutate=True,
                can_run_now=False,
            )

    return None


def list_jobs(config: JobsConfig) -> dict[str, Any]:
    jobs = read_jobs_file(config.jobs_file, profile_home=config.profile_home)
    return {
        "runtime": config.runtime,
        "checkedAt": _iso_now(),
        "canMutate": config.can_mutate,
        "canRunNow": config.can_run_now,
        "jobs": jobs,
    }


def _schedule_summary(job: dict[str, Any]) -> str:
    sched = job.get("schedule") if isinstance(job.get("schedule"), dict) else {}
    display = sched.get("display") or sched.get("expr") or ""
    tz = sched.get("timezone")
    if tz and tz not in display:
        return f"{display} ({tz})"
    return display


def _truncate_diff_value(value: str | None, limit: int = 160) -> str:
    if not value:
        return "None"
    single = " ".join(value.split())
    return single if len(single) <= limit else single[: limit - 1] + "…"


def diff_jobs(previous: list[dict[str, Any]], current: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Compute structured created/updated/paused/resumed/removed job events between two snapshots."""
    prev_by_id = {job["id"]: job for job in previous}
    curr_by_id = {job["id"]: job for job in current}
    events: list[dict[str, Any]] = []

    for job in current:
        job_id = job["id"]
        old = prev_by_id.get(job_id)
        if old is None:
            events.append({"event": "created", "job": job, "changes": []})
            continue

        changes: list[dict[str, str]] = []
        if old.get("name") != job.get("name"):
            changes.append({
                "field": "Name",
                "before": _truncate_diff_value(old.get("name")),
                "after": _truncate_diff_value(job.get("name")),
            })
        if _schedule_summary(old) != _schedule_summary(job) or (old.get("schedule") or {}).get("expr") != (job.get("schedule") or {}).get("expr"):
            changes.append({
                "field": "Schedule",
                "before": _truncate_diff_value(_schedule_summary(old)),
                "after": _truncate_diff_value(_schedule_summary(job)),
            })
        if old.get("prompt") != job.get("prompt"):
            changes.append({
                "field": "Prompt",
                "before": _truncate_diff_value(old.get("prompt"), 140),
                "after": _truncate_diff_value(job.get("prompt"), 140),
            })
        if old.get("deliver") != job.get("deliver"):
            changes.append({
                "field": "Delivery",
                "before": _truncate_diff_value(old.get("deliver")),
                "after": _truncate_diff_value(job.get("deliver")),
            })
        if old.get("skills") != job.get("skills"):
            changes.append({
                "field": "Skills",
                "before": ", ".join(old.get("skills") or []) or "None",
                "after": ", ".join(job.get("skills") or []) or "None",
            })
        if old.get("model") != job.get("model"):
            changes.append({
                "field": "Model",
                "before": _truncate_diff_value(old.get("model") or "Default"),
                "after": _truncate_diff_value(job.get("model") or "Default"),
            })
        if old.get("repeatTimes") != job.get("repeatTimes"):
            changes.append({
                "field": "Repeat",
                "before": f"{old['repeatTimes']} times" if old.get("repeatTimes") else "Forever",
                "after": f"{job['repeatTimes']} times" if job.get("repeatTimes") else "Forever",
            })

        status_changed = old.get("enabled") != job.get("enabled") or old.get("status") != job.get("status")
        if status_changed:
            if not changes:
                if job.get("status") == "paused" or job.get("enabled") is False:
                    events.append({"event": "paused", "job": job, "changes": []})
                elif job.get("status") == "active" and job.get("enabled") is True:
                    events.append({"event": "resumed", "job": job, "changes": []})
                else:
                    changes.append({
                        "field": "Status",
                        "before": str(old.get("status", "unknown")).capitalize(),
                        "after": str(job.get("status", "unknown")).capitalize(),
                    })
                    events.append({"event": "updated", "job": job, "changes": changes})
                continue
            changes.append({
                "field": "Status",
                "before": str(old.get("status", "unknown")).capitalize(),
                "after": str(job.get("status", "unknown")).capitalize(),
            })

        if changes:
            events.append({"event": "updated", "job": job, "changes": changes})

    for old in previous:
        if old["id"] not in curr_by_id:
            events.append({"event": "removed", "job": old, "changes": []})

    return events


def _atomic_mutate_json(path: Path, job_id: str, action: str) -> tuple[bool, str | None]:
    if not path.is_file():
        return False, "No scheduled jobs file exists for this agent."
    try:
        raw_text = path.read_text(encoding="utf-8")
        root = json.loads(raw_text)
    except (OSError, ValueError):
        return False, "Could not read this agent’s jobs file."

    wrapped = isinstance(root, dict) and isinstance(root.get("jobs"), list)
    if wrapped:
        entries = list(root["jobs"])
    elif isinstance(root, list):
        entries = list(root)
    else:
        return False, "Unexpected jobs file format."

    target_index = next(
        (idx for idx, item in enumerate(entries)
         if isinstance(item, dict) and str(item.get("id") or item.get("job_id") or "") == job_id),
        None,
    )
    if target_index is None:
        return False, f"Scheduled job {job_id} was not found."

    if action == "delete":
        del entries[target_index]
    elif action == "pause":
        updated = dict(entries[target_index])
        updated["enabled"] = False
        updated["state"] = "paused"
        entries[target_index] = updated
    elif action == "resume":
        updated = dict(entries[target_index])
        updated["enabled"] = True
        updated["state"] = "scheduled"
        entries[target_index] = updated
    else:
        return False, f"Action '{action}' is not supported without the runtime CLI."

    new_root = {**root, "jobs": entries} if wrapped else entries
    encoded = (json.dumps(new_root, ensure_ascii=False, indent=2) + "\n").encode("utf-8")

    try:
        mode = stat.S_IMODE(path.stat().st_mode)
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".jobs-", delete=False) as tmp:
            tmp_path = Path(tmp.name)
            try:
                tmp.write(encoded)
                tmp.flush()
                os.fsync(tmp.fileno())
                os.chmod(tmp_path, mode)
                os.replace(tmp_path, path)
            finally:
                tmp_path.unlink(missing_ok=True)
    except OSError:
        return False, "Could not write updated jobs file."
    return True, None


async def _run_hermes_cli(config: JobsConfig, action: str, job_id: str) -> tuple[bool, str | None]:
    if not config.cli_command:
        return False, None
    subcommand = {
        "pause": "pause",
        "resume": "resume",
        "delete": "remove",
        "run": "run",
    }.get(action)
    if subcommand is None:
        return False, f"Unsupported job action: {action}"

    env = os.environ.copy()
    if config.profile_home is not None:
        env["HERMES_HOME"] = str(config.profile_home)

    argv = [*config.cli_command, "cron", subcommand, job_id]
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env=env,
        )
        if action == "run":
            # `hermes cron run` can take minutes if the agent executes a full turn;
            # wait briefly to detect immediate errors, otherwise return triggered.
            try:
                stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=2.0)
            except TimeoutError:
                return True, None
        else:
            stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=_CLI_TIMEOUT_SECONDS)
    except (OSError, TimeoutError) as error:
        return False, f"Failed to run Hermes cron command: {error}"

    if proc.returncode == 0:
        return True, None
    message = _clean_text((stderr or stdout).decode("utf-8", errors="replace"), 240)
    return False, message or f"Hermes cron {subcommand} failed."


async def mutate_job(config: JobsConfig, *, job_id: Any, action: Any) -> dict[str, Any]:
    if not isinstance(job_id, str) or not _JOB_ID_RE.fullmatch(job_id.strip()):
        return {"ok": False, "error": "Invalid scheduled job ID."}
    clean_id = job_id.strip()
    if not isinstance(action, str) or action not in MUTATION_ACTIONS:
        return {"ok": False, "error": f"Unsupported job action. Use one of: {', '.join(sorted(MUTATION_ACTIONS))}."}
    if not config.can_mutate:
        return {"ok": False, "error": "This agent’s scheduled jobs are read-only."}

    ok = False
    error: str | None = None
    if config.runtime == "hermes" and config.cli_command:
        ok, error = await _run_hermes_cli(config, action, clean_id)
        # Fallback to atomic file edit if CLI failed only for non-run actions and file exists
        if not ok and action != "run" and config.jobs_file.is_file():
            file_ok, file_err = await asyncio.to_thread(_atomic_mutate_json, config.jobs_file, clean_id, action)
            if file_ok:
                ok, error = True, None
            elif not error:
                error = file_err
    elif action == "run":
        ok, error = False, "Triggering an immediate run is not supported on this host."
    else:
        ok, error = await asyncio.to_thread(_atomic_mutate_json, config.jobs_file, clean_id, action)

    snapshot = await asyncio.to_thread(list_jobs, config)
    result: dict[str, Any] = {
        "ok": ok,
        "action": action,
        "jobId": clean_id,
        **snapshot,
    }
    if not ok and error:
        result["error"] = error
    return result


def _file_stamp(path: Path) -> tuple[int, int] | None:
    try:
        info = path.stat()
        if stat.S_ISREG(info.st_mode):
            return (info.st_mtime_ns, info.st_size)
    except OSError:
        pass
    return None


async def publish_changes(config: JobsConfig, initialized: asyncio.Event, send) -> None:
    """Watch the agent's jobs file and push `_riptide/jobs/changed` whenever jobs are created/edited/removed."""
    await initialized.wait()
    last_stamp = _file_stamp(config.jobs_file)
    last_jobs = await asyncio.to_thread(read_jobs_file, config.jobs_file, profile_home=config.profile_home)

    while True:
        await asyncio.sleep(_POLL_INTERVAL_SECONDS)
        current_stamp = _file_stamp(config.jobs_file)
        if current_stamp == last_stamp:
            continue
        last_stamp = current_stamp
        current_jobs = await asyncio.to_thread(read_jobs_file, config.jobs_file, profile_home=config.profile_home)
        if current_jobs == last_jobs:
            continue
        events = diff_jobs(last_jobs, current_jobs)
        last_jobs = current_jobs
        payload = {
            "runtime": config.runtime,
            "checkedAt": _iso_now(),
            "canMutate": config.can_mutate,
            "canRunNow": config.can_run_now,
            "jobs": current_jobs,
            "events": events,
        }
        with suppress(Exception):
            await send({"jsonrpc": "2.0", "method": JOBS_CHANGED, "params": payload})

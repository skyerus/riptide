"""Per-executor subscription usage reader for Riptide ACP bridges.

Supports:
1. Per-executor Codex subscription usage via the host's signed-in Codex auth file
   (`https://chatgpt.com/backend-api/wham/usage`, matching T3 Code).
2. Per-executor Antigravity subscription usage via the official Antigravity CLI
   (`agy usage --json`).
3. T3 Code-compatible HTTP quota endpoints (`HttpQuotaResponse` v1) or direct
   Riptide usage snapshots over HTTP(S).
"""

from __future__ import annotations

import asyncio
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import shutil
import stat
import urllib.error
import urllib.parse
import urllib.request

USAGE_READ = "_riptide/usage/read"
CODEX_RUNTIME = "codex_app_server"
ANTIGRAVITY_RUNTIME = "antigravity_acp"
CODEX_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
OFFICIAL_AGY_PATHS = (
    "/usr/local/libexec/riptide/antigravity/current/agy",
    "/usr/local/libexec/riptide/antigravity/1.5.22/agy",
    "/var/lib/riptide-antigravity/.local/bin/agy",
)
MAX_RESPONSE_BYTES = 1024 * 1024
DEFAULT_TIMEOUT_SECONDS = 10.0

_DURATION_PART = re.compile(r"(\d+)\s*([dhm])", re.IGNORECASE)
_TEXT_PERCENT = re.compile(
    r"(?P<label>[A-Za-z0-9 ._/+()-]{2,48}?)\s*[:\-–]\s*(?P<pct>\d+(?:\.\d+)?)\s*%\s*(?P<dir>left|remaining|used)",
    re.IGNORECASE,
)
_TEXT_RESET = re.compile(r"resets?\s+in\s+((?:\d+\s*[dhm]\s*)+)", re.IGNORECASE)


@dataclass(frozen=True)
class UsageConfig:
    provider: str | None = None
    source_url: str | None = None
    token_file: Path | None = None
    account_id: str | None = None
    command: str | None = None
    provider_name: str | None = None
    codex_auth_file: str | None = None
    antigravity_enabled: bool = False
    workspace: str | None = None

    @property
    def enabled(self) -> bool:
        return bool(self.source_url or self.provider or self.codex_auth_file or self.antigravity_enabled)


def validate_config(config: UsageConfig) -> None:
    if config.provider is not None and config.provider not in ("antigravity", "codex", "http"):
        raise ValueError("Unsupported --usage-provider. Use 'antigravity', 'codex', or 'http'.")
    if config.source_url is not None:
        parsed = urllib.parse.urlsplit(config.source_url)
        if parsed.scheme not in ("http", "https") or not parsed.netloc or parsed.username or parsed.password:
            raise ValueError("Use an http(s) URL without embedded credentials for --usage-source.")
    if config.provider == "http" and not config.source_url:
        raise ValueError("--usage-provider http requires --usage-source.")
    if config.token_file is not None:
        if not config.token_file.is_absolute():
            raise ValueError("An absolute path is required for --usage-token-file.")
        read_bearer_token(config.token_file)
    if config.command is not None and not os.path.isabs(config.command):
        raise ValueError("An absolute executable path is required for --usage-command.")
    if config.codex_auth_file is not None and not os.path.isabs(config.codex_auth_file):
        raise ValueError("An absolute path is required for the Codex auth file.")


def read_bearer_token(path: Path) -> str:
    with path.open(encoding="ascii") as file:
        if stat.S_IMODE(os.fstat(file.fileno()).st_mode) != 0o600:
            raise ValueError("The usage token file must be mode 0600.")
        token = file.read(4097).strip()
    if not token or any(ch in token for ch in ("\r", "\n")):
        raise ValueError("Expected a single-line bearer token.")
    return token


def _iso_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _clamp_percent(value: float) -> float:
    return max(0.0, min(100.0, round(float(value), 2)))


def _infer_kind(duration_mins: int | None, raw_kind: str | None = None) -> str:
    if raw_kind in ("session", "weekly", "monthly", "other"):
        return raw_kind
    if raw_kind:
        lower = raw_kind.lower()
        if "week" in lower or "7d" in lower:
            return "weekly"
        if "month" in lower or "30d" in lower:
            return "monthly"
        if "5h" in lower or "session" in lower or "hour" in lower or "rolling" in lower:
            return "session"
    if isinstance(duration_mins, int) and duration_mins > 0:
        if duration_mins >= 43_200:
            return "monthly"
        if duration_mins >= 10_080:
            return "weekly"
        return "session"
    return "other"


def _normalize_resets_at(value) -> str | None:
    if isinstance(value, (int, float)) and value > 0:
        seconds = value / 1000.0 if value > 10_000_000_000 else float(value)
        return datetime.fromtimestamp(seconds, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            dt = datetime.fromisoformat(text.replace("Z", "+00:00"))
            if dt.timestamp() <= 0:
                return None
        except ValueError:
            pass
        return text
    return None


def _codex_plan_label(plan_type: str | None) -> str | None:
    if not isinstance(plan_type, str) or not plan_type.strip():
        return None
    normalized = plan_type.strip().lower()
    mapping = {
        "plus": "ChatGPT Plus",
        "pro": "ChatGPT Pro",
        "team": "ChatGPT Team",
        "enterprise": "ChatGPT Enterprise",
        "edu": "ChatGPT Edu",
        "go": "ChatGPT Go",
        "free": "ChatGPT Free",
    }
    return mapping.get(normalized, plan_type.strip().capitalize())


def _normalize_window(raw: dict, fallback_index: int) -> dict | None:
    if not isinstance(raw, dict):
        return None
    used = raw.get("usedPercent")
    if used is None:
        used = raw.get("used_percent")
    if used is None and isinstance(raw.get("remainingPercent"), (int, float)):
        used = 100.0 - float(raw["remainingPercent"])
    if used is None and isinstance(raw.get("remaining_percent"), (int, float)):
        used = 100.0 - float(raw["remaining_percent"])
    if used is None and isinstance(raw.get("remainingFraction"), (int, float)):
        used = (1.0 - float(raw["remainingFraction"])) * 100.0
    if used is None and isinstance(raw.get("remaining_fraction"), (int, float)):
        used = (1.0 - float(raw["remaining_fraction"])) * 100.0
    if not isinstance(used, (int, float)):
        return None

    duration = raw.get("windowDurationMins")
    if duration is None:
        duration = raw.get("windowDurationMinutes")
    if duration is None and isinstance(raw.get("limit_window_seconds"), (int, float)):
        duration = int(round(raw["limit_window_seconds"] / 60.0))
    if not isinstance(duration, int) or duration <= 0:
        duration = None

    raw_kind = raw.get("kind") if isinstance(raw.get("kind"), str) else None
    kind = _infer_kind(duration, raw_kind)
    label = raw.get("label") or raw.get("name") or raw.get("bucket") or raw.get("model")
    if not isinstance(label, str) or not label.strip():
        label = {"session": "Session", "weekly": "Weekly", "monthly": "Monthly"}.get(kind, "Usage")
    else:
        label = label.strip()

    window_id = raw.get("id")
    if not isinstance(window_id, str) or not window_id.strip():
        slug = re.sub(r"[^a-z0-9]+", "-", label.lower()).strip("-") or f"window-{fallback_index}"
        window_id = f"{slug}-{kind}"

    result = {
        "id": window_id.strip(),
        "kind": kind,
        "label": label,
        "usedPercent": _clamp_percent(used),
    }
    group = raw.get("group")
    if isinstance(group, str) and group.strip():
        result["group"] = group.strip()
    if duration is not None:
        result["windowDurationMins"] = duration
    resets = _normalize_resets_at(raw.get("resetsAt") or raw.get("resets_at") or raw.get("resetTime") or raw.get("reset_at"))
    if resets is not None:
        result["resetsAt"] = resets
    model_ids = raw.get("modelIds") or raw.get("modelIDs") or raw.get("models")
    if isinstance(model_ids, list):
        cleaned = [m.strip() for m in model_ids if isinstance(m, str) and m.strip()]
        if cleaned:
            result["modelIds"] = cleaned
    return result


def parse_codex_wham_payload(payload: dict) -> dict:
    """Parse ChatGPT WHAM `/backend-api/wham/usage` response (matching T3 Code)."""
    checked_at = _iso_now()
    plan_type = payload.get("plan_type")
    rate_limit = payload.get("rate_limit")
    windows = []
    if isinstance(rate_limit, dict):
        is_monthly = isinstance(plan_type, str) and plan_type.lower() in ("free", "go")
        for key, fallback_mins in (("primary_window", 43_200 if is_monthly else 300),
                                   ("secondary_window", 10_080)):
            entry = rate_limit.get(key)
            if not isinstance(entry, dict):
                continue
            seconds = entry.get("limit_window_seconds")
            mins = int(round(seconds / 60.0)) if isinstance(seconds, (int, float)) and seconds > 0 else fallback_mins
            kind = _infer_kind(mins)
            win = _normalize_window({
                "id": f"codex:{'primary' if key == 'primary_window' else 'secondary'}",
                "kind": kind,
                "label": {"session": "Session", "weekly": "Weekly", "monthly": "Monthly"}.get(kind, "Usage"),
                "usedPercent": entry.get("used_percent"),
                "windowDurationMins": mins,
                "resetsAt": entry.get("reset_at"),
            }, len(windows))
            if win is not None:
                windows.append(win)
    result = {"providerName": "Codex", "checkedAt": checked_at, "windows": windows}
    plan_label = _codex_plan_label(plan_type)
    if plan_label:
        result["planLabel"] = plan_label
    if not windows:
        result["unavailable"] = {"reason": "unsupported", "message": "No Codex subscription limits were reported."}
    return result


def parse_http_quota_payload(payload: dict, *, account_id: str | None = None,
                             provider_name: str | None = None) -> dict:
    """Parse either T3 Code's HttpQuotaResponse v1 or a direct Riptide usage snapshot."""
    checked_at = payload.get("checkedAt") if isinstance(payload.get("checkedAt"), str) else _iso_now()
    if payload.get("version") == 1 and isinstance(payload.get("accounts"), list):
        accounts = [a for a in payload["accounts"] if isinstance(a, dict)]
        if account_id:
            selected = [a for a in accounts if a.get("id") == account_id or a.get("label") == account_id]
        else:
            selected = accounts[:1]
        if not selected:
            return {
                "providerName": provider_name,
                "checkedAt": checked_at,
                "windows": [],
                "unavailable": {"reason": "probeFailed", "message": "No matching usage account was reported."},
            }
        account = selected[0]
        windows = []
        for idx, raw in enumerate(account.get("windows") or []):
            win = _normalize_window(raw, idx)
            if win is not None:
                windows.append(win)
        name = provider_name or (account.get("label") if isinstance(account.get("label"), str) else None)
        plan = account.get("planLabel") or account.get("plan")
        snapshot = {"checkedAt": checked_at, "windows": windows}
        if name:
            snapshot["providerName"] = name
        if isinstance(plan, str) and plan.strip():
            snapshot["planLabel"] = plan.strip()
        if not windows:
            snapshot["unavailable"] = {"reason": "unsupported", "message": "No subscription limits reported."}
        return snapshot

    windows = []
    for idx, raw in enumerate(payload.get("windows") or []):
        win = _normalize_window(raw, idx)
        if win is not None:
            windows.append(win)
    snapshot = {"checkedAt": checked_at, "windows": windows}
    name = provider_name or (payload.get("providerName") if isinstance(payload.get("providerName"), str) else None)
    if name:
        snapshot["providerName"] = name
    plan = payload.get("planLabel") or payload.get("plan")
    if isinstance(plan, str) and plan.strip():
        snapshot["planLabel"] = plan.strip()
    if isinstance(payload.get("unavailable"), dict):
        snapshot["unavailable"] = payload["unavailable"]
    elif not windows:
        snapshot["unavailable"] = {"reason": "unsupported", "message": "No subscription limits reported."}
    return snapshot


def _models_from_group_description(description: str | None) -> list[str]:
    if not isinstance(description, str) or ":" not in description:
        return []
    _, tail = description.split(":", 1)
    models = []
    for part in tail.split(","):
        cleaned = part.strip().rstrip(".")
        if cleaned:
            models.append(cleaned)
    return models


def _window_duration_for_label(window_name: str | None) -> int | None:
    if not isinstance(window_name, str):
        return None
    lower = window_name.strip().lower()
    if lower in ("5h", "5hr", "5-hour", "session"):
        return 300
    if lower in ("weekly", "7d", "1w", "week"):
        return 10_080
    if lower in ("monthly", "30d", "month"):
        return 43_200
    match = re.fullmatch(r"(\d+)\s*([dhm])", lower)
    if match:
        amount = int(match.group(1))
        unit = match.group(2)
        return amount * {"m": 1, "h": 60, "d": 1440}[unit]
    return None


def _kind_sort_order(kind: str) -> int:
    return {"session": 0, "weekly": 1, "monthly": 2, "other": 3}.get(kind, 3)


def parse_antigravity_usage_output(raw_text: str) -> dict:
    """Parse JSON or formatted text output from native `agy usage --json`."""
    checked_at = _iso_now()
    text = raw_text.strip()
    if not text:
        return {
            "providerName": "Antigravity",
            "checkedAt": checked_at,
            "windows": [],
            "unavailable": {"reason": "probeFailed", "message": "Antigravity returned an empty usage response."},
        }

    parsed = None
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        parsed = None

    if isinstance(parsed, dict):
        command_data = parsed.get("command", {}).get("data") if isinstance(parsed.get("command"), dict) else None
        groups = command_data.get("groups") if isinstance(command_data, dict) else parsed.get("groups")
        if isinstance(groups, list):
            windows = []
            for group_idx, group in enumerate(groups):
                if not isinstance(group, dict):
                    continue
                group_name = group.get("name")
                group_label = group_name.strip() if isinstance(group_name, str) and group_name.strip() else None
                group_models = _models_from_group_description(group.get("description"))
                group_windows = []
                for bucket_idx, bucket in enumerate(group.get("buckets") or []):
                    if not isinstance(bucket, dict):
                        continue
                    raw_window = bucket.get("window") if isinstance(bucket.get("window"), str) else None
                    duration = _window_duration_for_label(raw_window)
                    kind = _infer_kind(duration, raw_window or bucket.get("name"))
                    candidate = {
                        "id": bucket.get("id") or f"group-{group_idx}-{bucket_idx}",
                        "kind": kind,
                        "label": {"session": "Session", "weekly": "Weekly", "monthly": "Monthly"}.get(
                            kind, bucket.get("name") or "Usage"
                        ),
                        "group": group_label,
                        "windowDurationMins": duration,
                        "remainingFraction": bucket.get("remaining_fraction"),
                        "remainingPercent": bucket.get("remaining_percent"),
                        "usedPercent": bucket.get("used_percent"),
                        "resetsAt": bucket.get("reset_time") or bucket.get("resets_at"),
                        "modelIds": group_models,
                    }
                    win = _normalize_window(candidate, len(windows) + len(group_windows))
                    if win is not None:
                        group_windows.append((bucket_idx, win))
                group_windows.sort(key=lambda item: (_kind_sort_order(item[1]["kind"]), item[0]))
                windows.extend(item[1] for item in group_windows)
            if windows:
                plan = (
                    (command_data.get("planLabel") or command_data.get("plan") or command_data.get("tier"))
                    if isinstance(command_data, dict) else None
                ) or parsed.get("planLabel") or parsed.get("plan") or parsed.get("tier")
                result = {"providerName": "Antigravity", "checkedAt": checked_at, "windows": windows}
                if isinstance(plan, str) and plan.strip():
                    result["planLabel"] = plan.strip()
                return result

        for list_key in ("windows", "quotas", "buckets", "pools", "limits"):
            items = parsed.get(list_key)
            if isinstance(items, list):
                windows = [w for idx, raw in enumerate(items) if (w := _normalize_window(raw, idx)) is not None]
                if windows:
                    plan = parsed.get("planLabel") or parsed.get("plan") or parsed.get("tier")
                    result = {"providerName": "Antigravity", "checkedAt": checked_at, "windows": windows}
                    if isinstance(plan, str) and plan.strip():
                        result["planLabel"] = plan.strip()
                    return result

        models_map = parsed.get("models")
        if isinstance(models_map, dict):
            windows = []
            for idx, (model_key, entry) in enumerate(models_map.items()):
                if not isinstance(entry, dict):
                    continue
                display = entry.get("displayName") or entry.get("label") or model_key
                for quota_key, kind, mins in (("quotaInfo", "session", 300), ("weeklyQuotaInfo", "weekly", 10_080)):
                    info = entry.get(quota_key)
                    if not isinstance(info, dict):
                        continue
                    candidate = {
                        "id": f"{model_key}:{kind}",
                        "kind": kind,
                        "label": str(display),
                        "group": str(display),
                        "windowDurationMins": mins,
                        "modelIds": [model_key],
                        **info,
                    }
                    win = _normalize_window(candidate, idx)
                    if win is not None:
                        windows.append(win)
            if windows:
                plan = parsed.get("planLabel") or parsed.get("plan") or parsed.get("tier")
                result = {"providerName": "Antigravity", "checkedAt": checked_at, "windows": windows}
                if isinstance(plan, str) and plan.strip():
                    result["planLabel"] = plan.strip()
                return result

        for text_key in ("result", "response", "text", "output", "message"):
            if isinstance(parsed.get(text_key), str) and parsed[text_key].strip():
                text = parsed[text_key]
                break

    windows = []
    now = datetime.now(timezone.utc)
    for idx, line in enumerate(text.splitlines()):
        match = _TEXT_PERCENT.search(line)
        if not match:
            continue
        label = match.group("label").strip()
        pct = float(match.group("pct"))
        direction = match.group("dir").lower()
        used = pct if direction == "used" else 100.0 - pct
        lower_line = line.lower()
        kind = _infer_kind(None, "weekly" if "week" in lower_line or "7d" in lower_line else
                           "monthly" if "month" in lower_line else
                           "session" if "5h" in lower_line or "session" in lower_line else None)
        resets_at = None
        reset_match = _TEXT_RESET.search(line)
        if reset_match:
            delta = timedelta()
            for amount, unit in _DURATION_PART.findall(reset_match.group(1)):
                n = int(amount)
                if unit.lower() == "d":
                    delta += timedelta(days=n)
                elif unit.lower() == "h":
                    delta += timedelta(hours=n)
                else:
                    delta += timedelta(minutes=n)
            if delta.total_seconds() > 0:
                resets_at = (now + delta).strftime("%Y-%m-%dT%H:%M:%SZ")
        win = _normalize_window({
            "kind": kind,
            "label": label,
            "usedPercent": used,
            "resetsAt": resets_at,
        }, idx)
        if win is not None:
            windows.append(win)

    if windows:
        return {"providerName": "Antigravity", "checkedAt": checked_at, "windows": windows}
    return {
        "providerName": "Antigravity",
        "checkedAt": checked_at,
        "windows": [],
        "unavailable": {"reason": "probeFailed", "message": "Could not parse Antigravity usage output."},
    }


def _fetch_json_sync(url: str, headers: dict[str, str], timeout: float) -> dict:
    request = urllib.request.Request(url, headers={"Accept": "application/json", **headers}, method="GET")
    with urllib.request.urlopen(request, timeout=timeout) as response:
        if response.status < 200 or response.status >= 300:
            raise ValueError(f"Usage endpoint returned HTTP {response.status}.")
        raw = response.read(MAX_RESPONSE_BYTES + 1)
        if len(raw) > MAX_RESPONSE_BYTES:
            raise ValueError("Usage endpoint response exceeded 1 MiB.")
    data = json.loads(raw.decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("Usage endpoint did not return a JSON object.")
    return data


def _resolve_antigravity_binary(configured: str | None) -> str | None:
    if configured and os.access(configured, os.X_OK):
        return configured
    for candidate in OFFICIAL_AGY_PATHS:
        if os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("agy")


async def _read_codex_usage(auth_file: str, timeout: float) -> dict:
    from codex_dictation import DictationError, codex_login

    checked_at = _iso_now()
    try:
        access, account = codex_login(auth_file, None)
    except DictationError:
        return {
            "providerName": "Codex",
            "checkedAt": checked_at,
            "windows": [],
            "unavailable": {"reason": "probeFailed", "message": "Sign in to Codex on the host to view usage."},
        }
    headers = {
        "Authorization": f"Bearer {access}",
        "OpenAI-Beta": "codex-1",
        "Originator": "Codex Desktop",
        "Chatgpt-Account-Id": account,
    }
    try:
        payload = await asyncio.to_thread(_fetch_json_sync, CODEX_USAGE_URL, headers, timeout)
        return parse_codex_wham_payload(payload)
    except (OSError, ValueError, json.JSONDecodeError, urllib.error.URLError):
        return {
            "providerName": "Codex",
            "checkedAt": checked_at,
            "windows": [],
            "unavailable": {"reason": "probeFailed", "message": "Could not read Codex subscription usage."},
        }


async def _read_antigravity_usage(command: str | None, timeout: float, *, workspace: str | None = None) -> dict:
    import tempfile

    checked_at = _iso_now()
    binary = _resolve_antigravity_binary(command)
    if not binary:
        return {
            "providerName": "Antigravity",
            "checkedAt": checked_at,
            "windows": [],
            "unavailable": {"reason": "probeFailed", "message": "Antigravity CLI (agy) was not found on this host."},
        }
    argv = [binary, "usage", "--json"]
    cwd = workspace if workspace and os.path.isdir(workspace) else None
    real_home = Path(os.path.expanduser("~"))
    riptide_gemini_dir = real_home / ".riptide-antigravity"
    temp_home = None
    effective_home = str(real_home)
    if riptide_gemini_dir.is_dir():
        temp_home = tempfile.TemporaryDirectory(prefix="riptide-agy-usage-")
        os.chmod(temp_home.name, 0o700)
        os.symlink(str(riptide_gemini_dir), os.path.join(temp_home.name, ".gemini"))
        effective_home = temp_home.name
    env = {
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "LANG": "C.UTF-8",
        "HOME": effective_home,
        "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
    }
    try:
        try:
            process = await asyncio.create_subprocess_exec(
                *argv,
                cwd=cwd,
                stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=env,
            )
            stdout, _ = await asyncio.wait_for(process.communicate(), timeout=timeout)
        except (OSError, asyncio.TimeoutError):
            return {
                "providerName": "Antigravity",
                "checkedAt": checked_at,
                "windows": [],
                "unavailable": {"reason": "probeFailed", "message": "Antigravity did not answer the usage request in time."},
            }
        if process.returncode != 0:
            return {
                "providerName": "Antigravity",
                "checkedAt": checked_at,
                "windows": [],
                "unavailable": {"reason": "probeFailed", "message": "Antigravity could not read subscription usage."},
            }
        return parse_antigravity_usage_output(stdout.decode("utf-8", errors="replace"))
    finally:
        if temp_home is not None:
            temp_home.cleanup()


async def read_usage(config: UsageConfig, *, runtime: str | None = None,
                     timeout: float = DEFAULT_TIMEOUT_SECONDS) -> dict:
    checked_at = _iso_now()
    if runtime == ANTIGRAVITY_RUNTIME:
        if config.source_url and config.provider == "http":
            pass
        else:
            return await _read_antigravity_usage(config.command, timeout, workspace=config.workspace)
    elif runtime == CODEX_RUNTIME and config.codex_auth_file:
        return await _read_codex_usage(config.codex_auth_file, timeout)

    if config.source_url:
        token = read_bearer_token(config.token_file) if config.token_file else None
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        try:
            payload = await asyncio.to_thread(_fetch_json_sync, config.source_url, headers, timeout)
            return parse_http_quota_payload(payload, account_id=config.account_id,
                                            provider_name=config.provider_name)
        except (OSError, ValueError, json.JSONDecodeError, urllib.error.URLError):
            return {
                **({"providerName": config.provider_name} if config.provider_name else {}),
                "checkedAt": checked_at,
                "windows": [],
                "unavailable": {"reason": "probeFailed", "message": "Could not read the usage quota source."},
            }

    if config.provider == "antigravity":
        return await _read_antigravity_usage(config.command, timeout, workspace=config.workspace)
    if config.provider == "codex" or config.codex_auth_file:
        if config.codex_auth_file:
            return await _read_codex_usage(config.codex_auth_file, timeout)
    if config.antigravity_enabled:
        return await _read_antigravity_usage(config.command, timeout, workspace=config.workspace)

    return {
        "checkedAt": checked_at,
        "windows": [],
        "unavailable": {"reason": "unsupported", "message": "Subscription usage is not configured on this host."},
    }

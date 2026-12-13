import argparse
import base64
import hashlib
import hmac
import json
import logging
import os
import re
import stat
import tempfile
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote


MAX_DEVICES = 8
MAX_EVENTS = 250
WORKSPACE_ID = r"[A-Za-z0-9._-]{1,160}"
CHAT_ID = r"[A-Za-z0-9._:-]{1,240}"
UUID_PATTERN = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
CALL_MUTE_SECONDS = 120
HOLD_SECONDS = 600
PRESENCE_SECONDS = 45
FOCUS_GRACE_SECONDS = 12
INBOX_SECONDS = 3600
LIVE_ACTIVITY_NAME = "AgentActivity"
LIVE_ACTIVITY_STALE_SECONDS = 10 * 60
LIVE_ACTIVITY_DISMISS_SECONDS = 5 * 60
LIVE_ACTIVITY_MAX_BYTES = 4096
LIVE_ACTIVITY_MAX_ROWS = 5
LIVE_ACTIVITY_TERMINAL_TTL_SECONDS = 15 * 60
LIVE_ACTIVITY_PHASE_PRIORITY = {
    "waiting_for_approval": 0,
    "waiting_for_input": 0,
    "failed": 1,
    "starting": 2,
    "running": 2,
    "completed": 3,
    "stale": 3,
}
LIVE_ACTIVITY_PHASE_STATUS = {
    "waiting_for_approval": "Approval",
    "waiting_for_input": "Input",
    "failed": "Failed",
    "starting": "Connecting",
    "running": "Working",
    "completed": "Done",
    "stale": "Out of date",
}
REASONS = {
    "approval": "Approval needed",
    "input": "Waiting for your input",
    "reply": "Reply ready",
}


def truncate_live_text(value, max_length):
    text = (value or "").strip()
    if len(text) <= max_length:
        return text
    if max_length <= 3:
        return text[:max_length]
    return text[: max_length - 3].rstrip() + "..."


def live_activity_deep_link(workspace, chat):
    if not workspace or not chat:
        return "/"
    return f"/thread?workspace={quote(workspace, safe='')}&chat={quote(chat, safe='')}"


def build_live_activity_aggregate(workspace, rows, now):
    now_iso = datetime.fromtimestamp(now, tz=timezone.utc).isoformat().replace("+00:00", "Z")
    active = []
    recent_terminal = []
    for row in rows:
        phase = row.get("phase")
        if phase not in LIVE_ACTIVITY_PHASE_STATUS:
            continue
        updated = float(row.get("updatedAt", now))
        if phase in ("completed", "failed"):
            if 0 <= now - updated <= LIVE_ACTIVITY_TERMINAL_TTL_SECONDS:
                recent_terminal.append(row)
        else:
            active.append(row)

    def format_row(row):
        phase = row["phase"]
        updated = float(row.get("updatedAt", now))
        updated_iso = datetime.fromtimestamp(updated, tz=timezone.utc).isoformat().replace("+00:00", "Z")
        return {
            "environmentId": workspace,
            "threadId": row["chat"],
            "projectTitle": truncate_live_text(row.get("projectTitle") or "Agent", 120),
            "threadTitle": truncate_live_text(row.get("threadTitle") or "Main Chat", 120),
            "modelTitle": truncate_live_text(row.get("modelTitle") or "", 120),
            "phase": phase,
            "status": LIVE_ACTIVITY_PHASE_STATUS[phase],
            "updatedAt": updated_iso,
            "deepLink": live_activity_deep_link(workspace, row["chat"]),
        }

    recent_terminal.sort(key=lambda r: float(r.get("updatedAt", 0)), reverse=True)
    if not active:
        if not recent_terminal:
            return None
        newest = recent_terminal[0]
        return {
            "title": "Riptide",
            "subtitle": "Agent work failed" if newest["phase"] == "failed" else "Agent work completed",
            "activeCount": 0,
            "updatedAt": now_iso,
            "activities": [format_row(r) for r in recent_terminal[:LIVE_ACTIVITY_MAX_ROWS]],
        }

    active.sort(key=lambda r: (LIVE_ACTIVITY_PHASE_PRIORITY.get(r["phase"], 3), -float(r.get("updatedAt", 0))))
    displayed = active[:LIVE_ACTIVITY_MAX_ROWS]
    if len(displayed) < LIVE_ACTIVITY_MAX_ROWS:
        active_chats = {r["chat"] for r in displayed}
        for row in recent_terminal:
            if row["chat"] not in active_chats:
                displayed.append(row)
                if len(displayed) == LIVE_ACTIVITY_MAX_ROWS:
                    break
    return {
        "title": "Riptide",
        "subtitle": "Agent work in progress",
        "activeCount": len(active),
        "updatedAt": now_iso,
        "activities": [format_row(r) for r in displayed],
    }


def fit_live_activity_payload(event_kind, state_payload, now, alert=None):
    timestamp = int(now)

    def make_payload(state, current_alert):
        aps = {"timestamp": timestamp, "event": event_kind}
        if state is not None:
            aps["content-state"] = {
                "name": LIVE_ACTIVITY_NAME,
                "props": json.dumps(state, separators=(",", ":"), ensure_ascii=False),
            }
        if current_alert:
            aps["alert"] = {
                "title": current_alert["title"],
                "body": current_alert["body"],
                "sound": "default",
            }
        if event_kind == "end":
            aps["dismissal-date"] = timestamp + (LIVE_ACTIVITY_DISMISS_SECONDS if state is not None else 15)
        else:
            aps["stale-date"] = timestamp + LIVE_ACTIVITY_STALE_SECONDS
        return {"aps": aps}

    payload = make_payload(state_payload, alert)
    if state_payload is None:
        return payload

    def fits(candidate):
        return len(json.dumps(candidate, separators=(",", ":"), ensure_ascii=False).encode("utf-8")) <= LIVE_ACTIVITY_MAX_BYTES

    activities = state_payload.get("activities") or []
    row_count = len(activities)
    max_text = 120
    while not fits(payload) and (row_count > 0 or max_text > 8):
        if max_text > 8:
            max_text = max(8, int(max_text * 0.8))
        else:
            row_count -= 1
            max_text = 120
        trimmed_state = {
            **state_payload,
            "activities": [
                {
                    **row,
                    "projectTitle": truncate_live_text(row.get("projectTitle", ""), max_text),
                    "threadTitle": truncate_live_text(row.get("threadTitle", ""), max_text),
                    "modelTitle": truncate_live_text(row.get("modelTitle", ""), max_text),
                }
                for row in activities[:row_count]
            ],
        }
        trimmed_alert = (
            {
                "title": truncate_live_text(alert["title"], max_text),
                "body": truncate_live_text(alert["body"], max_text),
            }
            if alert
            else None
        )
        payload = make_payload(trimmed_state, trimmed_alert)
    return payload


def reply_preview(text):
    if not isinstance(text, str):
        return None
    for line in text.splitlines():
        content = line.strip()
        if content:
            preview = content if len(content) <= 180 else content[:179].rstrip() + "…"
            return preview.encode("utf-8", errors="replace").decode("utf-8")
    return None


def read_secret(path):
    file = Path(path)
    permissions = file.stat().st_mode
    if not stat.S_ISREG(permissions) or permissions & 0o077:
        raise ValueError("Credential files must be private regular files (mode 0600).")
    return file.read_text(encoding="utf-8").strip()


def valid(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def token_from(path):
    value = read_secret(path)
    if not valid(value, r"[A-Za-z0-9_.~+/=-]{32,512}"):
        raise ValueError("Use a long random relay token.")
    return value


def atomic_json(path, contents):
    descriptor, temporary = tempfile.mkstemp(prefix=".riptide-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(contents, stream)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


@dataclass(frozen=True)
class AttentionEvent:
    workspace: str
    chat: str
    reason: str
    event_id: str
    preview: str | None = None
    reply_row: int | None = None

    @property
    def target(self):
        return (self.workspace, self.chat, self.reason)

    @property
    def delivery_target(self):
        return (*self.target, self.event_id) if self.reason == "reply" else self.target

    @classmethod
    def parse(cls, body):
        workspace, chat, reason, event_id = (body.get(key) for key in ("workspace", "chat", "reason", "eventID"))
        if (not valid(workspace, WORKSPACE_ID)
                or not valid(chat, CHAT_ID)
                or not isinstance(reason, str) or reason not in REASONS
                or not valid(event_id, r"[A-Za-z0-9._:-]{1,160}")):
            raise ValueError("Invalid event identifiers.")
        preview = reply_preview(body.get("preview")) if reason == "reply" else None
        row = body.get("replyRow")
        return cls(workspace, chat, reason, event_id, preview,
                   row if reason == "reply" and type(row) is int and 0 < row < 2**63 else None)


class AttentionState:
    def __init__(self, *, send=None, send_live_activity=None, device_file=None, clock=time.time):
        self.send = send
        self.send_live_activity = send_live_activity
        self.device_file = device_file
        self.clock = clock
        self.presence = {}
        self.devices = {}
        self.pending = {}
        self.seen = {}
        self.inbox = {}
        self.reply_receipts = {}
        if device_file and device_file.exists():
            for row in json.loads(read_secret(device_file)).values():
                self.register(row, save=False)
                mute = row.get("callReplyMute")
                if row["id"] in self.devices and isinstance(mute, dict) and mute.get("expires", 0) > self.clock():
                    self.devices[row["id"]]["callReplyMute"] = mute

    def report_presence(self, body):
        workspace = body.get("workspace")
        if not valid(workspace, WORKSPACE_ID):
            raise ValueError("Presence must name a paired workspace.")
        if type(body.get("active")) is not bool:
            raise ValueError("Presence must be an explicit boolean.")
        now = self.clock()
        self.presence = {key: row for key, row in self.presence.items() if now - row[0] <= PRESENCE_SECONDS}
        previous = self.presence.get(workspace)
        if previous is None and len(self.presence) >= 100:
            oldest = min(self.presence, key=lambda key: self.presence[key][0])
            self.presence.pop(oldest)
        active = body["active"]
        self.presence[workspace] = (now, active, now if active else (previous[2] if previous else None))

    def effective_presence(self, workspace):
        sample = self.presence.get(workspace)
        now = self.clock()
        if sample is None or not 0 <= now - sample[0] <= PRESENCE_SECONDS:
            return None
        observed, active, last_active = sample
        if not active and last_active is not None and 0 <= now - last_active < FOCUS_GRACE_SECONDS:
            return {"active": True, "observedAt": last_active}
        return {"active": active, "observedAt": observed}

    def latest_presence(self):
        fresh = (self.effective_presence(workspace) for workspace in self.presence)
        return max((sample for sample in fresh if sample is not None),
                   key=lambda sample: (sample["active"], sample["observedAt"]), default=None)

    def register(self, body, *, save=True):
        device, token, environment, policy = (body.get(key) for key in ("id", "token", "environment", "policy"))
        if not valid(device, r"[0-9a-fA-F-]{36}") or environment not in ("development", "production"):
            raise ValueError("Invalid device registration.")
        workspace = body.get("workspace")
        if workspace is not None and not valid(workspace, WORKSPACE_ID):
            raise ValueError("Invalid device workspace.")
        if not isinstance(policy, dict) or policy.get("delivery") not in ("off", "whenAway", "always"):
            raise ValueError("Invalid alert settings.")
        if not all(type(policy.get(key)) is bool for key in ("approvals", "replies")):
            raise ValueError("Invalid alert settings.")
        live_activities_enabled = policy.get("liveActivities", True)
        if type(live_activities_enabled) is not bool:
            raise ValueError("Invalid alert settings.")
        if token is None or policy["delivery"] == "off":
            self.remove(device, save=save)
            return
        if not valid(token, r"[0-9a-f]{32,256}") or len(token) % 2 != 0:
            raise ValueError("Invalid device token.")
        has_live_token = "liveActivityToken" in body
        live_activity_token = body.get("liveActivityToken")
        if live_activity_token is not None:
            if not valid(live_activity_token, r"[0-9a-f]{32,256}") or len(live_activity_token) % 2 != 0:
                raise ValueError("Invalid live activity token.")
        if self.send is None:
            raise RuntimeError("APNs is not configured.")
        if device not in self.devices and len(self.devices) >= MAX_DEVICES:
            raise RuntimeError("Device capacity reached.")
        previous = self.devices.get(device, {})
        resolved_live_token = (
            (live_activity_token if has_live_token else previous.get("liveActivityToken"))
            if live_activities_enabled
            else None
        )
        self.devices[device] = {
            "id": device,
            "token": token,
            "environment": environment,
            "policy": {
                "delivery": policy["delivery"],
                "approvals": policy["approvals"],
                "replies": policy["replies"],
                "liveActivities": live_activities_enabled,
            },
            "workspace": workspace,
            "replyPreload": body.get("replyPreload") is True,
            "liveActivityToken": resolved_live_token,
        }
        mute = previous.get("callReplyMute")
        if mute and previous["workspace"] == workspace and mute["expires"] > self.clock():
            self.devices[device]["callReplyMute"] = mute
        if save:
            self.persist()

    def update_call_reply_mute(self, body):
        device, call, workspace, chat, active = (
            body.get(key) for key in ("id", "call", "workspace", "chat", "active")
        )
        if (not valid(device, UUID_PATTERN) or not valid(call, UUID_PATTERN)
                or not valid(workspace, WORKSPACE_ID) or not valid(chat, CHAT_ID)
                or type(active) is not bool):
            raise ValueError("Invalid call reply mute.")
        registration = self.devices.get(device)
        if registration is None:
            return
        if registration["workspace"] not in (None, workspace):
            raise ValueError("Call must belong to the device workspace.")
        current = registration.get("callReplyMute")
        if active:
            now = self.clock()
            registration["callReplyMute"] = {"call": call, "workspace": workspace, "chat": chat,
                                             "expires": now + CALL_MUTE_SECONDS}
            self.pending = {
                key: item for key, item in self.pending.items()
                if key[0] != device or not self.call_mutes_reply(registration, item[0], now)
            }
        elif current and current["call"] == call and (current["workspace"], current["chat"]) == (workspace, chat):
            del registration["callReplyMute"]
        else:
            return
        self.persist()

    @staticmethod
    def call_mutes_reply(registration, event, now):
        mute = registration.get("callReplyMute")
        return (event.reason == "reply" and mute is not None and mute["expires"] > now
                and (mute["workspace"], mute["chat"]) == (event.workspace, event.chat))

    def remove(self, device, *, save=True):
        if self.devices.pop(device, None) is not None:
            self.pending = {key: value for key, value in self.pending.items() if key[0] != device}
            if save:
                self.persist()

    def persist(self):
        if self.device_file is not None:
            atomic_json(self.device_file, self.devices)

    def publish(self, body):
        event = AttentionEvent.parse(body)
        disposition = body.get("state", "active")
        key = (*event.target, event.event_id)
        now = self.clock()
        if disposition == "resolved":
            self.remember(key, now)
            self.reply_receipts.pop(key, None)
            self.pending = {
                key: item for key, item in self.pending.items()
                if key[1] != event.delivery_target or item[0].event_id != event.event_id
            }
            current = self.inbox.get(event.target)
            if current and current[0].event_id == event.event_id:
                self.inbox.pop(event.target)
            return
        if disposition != "active":
            raise ValueError("Invalid activity state.")
        if key in self.seen:
            return
        self.remember(key, now)
        self.inbox[event.target] = (event, now)
        if event.reply_row is not None:
            self.reply_receipts[key] = (event, now)
            if len(self.reply_receipts) > MAX_EVENTS:
                self.reply_receipts.pop(next(iter(self.reply_receipts)))
        if len(self.inbox) > 100:
            self.inbox.pop(next(iter(self.inbox)))
        for device, registration in self.devices.items():
            if (registration["workspace"] in (None, event.workspace)
                    and not self.call_mutes_reply(registration, event, now)):
                self.pending[(device, event.delivery_target)] = (event, now, now, 0)
        while len(self.pending) > MAX_EVENTS:
            self.pending.pop(next(iter(self.pending)))

    def remember(self, key, now):
        self.seen.pop(key, None)
        self.seen[key] = now
        if len(self.seen) > MAX_EVENTS * 2:
            self.seen.pop(next(iter(self.seen)))

    def entries(self):
        now = self.clock()
        self.inbox = {key: row for key, row in self.inbox.items() if 0 <= now - row[1] <= INBOX_SECONDS}
        latest = sorted(self.inbox.values(), key=lambda row: row[1], reverse=True)
        return [{"workspace": event.workspace, "chat": event.chat, "eventID": event.event_id,
                 "reason": event.reason, "observedAt": date} for event, date in latest]

    def flush(self):
        now = self.clock()
        if self.send is None:
            return
        attempted = 0
        for key, entry in list(self.pending.items()):
            if key not in self.pending:
                continue
            device_id, _ = key
            device = self.devices.get(device_id)
            event, created, due, retries = entry
            if not device or now - created > HOLD_SECONDS:
                self.pending.pop(key, None)
                continue
            policy = device["policy"]
            enabled = policy["replies"] if event.reason == "reply" else policy["approvals"]
            if not enabled:
                self.pending.pop(key, None)
                continue
            desktop_active = (self.effective_presence(event.workspace) or {}).get("active", False)
            if due > now or (desktop_active and policy["delivery"] == "whenAway"):
                continue
            attempted += 1
            outcome = self.send(device, event)
            if outcome == "invalid":
                self.remove(device_id)
            elif outcome == "retry" and retries < 3:
                self.pending[key] = (event, created, now + (3 << retries), retries + 1)
            else:
                self.pending.pop(key, None)
            if attempted >= 2:
                break

    def push_live_activity(self, workspace, rows):
        if self.send_live_activity is None:
            return
        now = self.clock()
        aggregate = build_live_activity_aggregate(workspace, rows, now)
        if aggregate is None:
            return
        event_kind = "update" if aggregate["activeCount"] > 0 else "end"
        changed = False
        for device in list(self.devices.values()):
            if device["workspace"] not in (None, workspace):
                continue
            if not device["policy"].get("liveActivities", True):
                continue
            if not device.get("liveActivityToken"):
                continue
            outcome = self.send_live_activity(device, event_kind, aggregate)
            if outcome == "invalid" or event_kind == "end":
                device["liveActivityToken"] = None
                changed = True
        if changed:
            self.persist()


class APNs:
    def __init__(self, *, team, key_id, topic, key_file):
        import httpx
        from cryptography.hazmat.primitives.serialization import load_pem_private_key
        from cryptography.hazmat.primitives.asymmetric import ec

        if not valid(team, r"[A-Z0-9]{10}") or not valid(key_id, r"[A-Z0-9]{10}") or not valid(topic, r"[A-Za-z0-9.-]{3,180}"):
            raise ValueError("Set a valid Apple team, key ID, and bundle ID.")
        self.key = load_pem_private_key(read_secret(key_file).encode(), password=None)
        if not isinstance(self.key, ec.EllipticCurvePrivateKey) or not isinstance(self.key.curve, ec.SECP256R1):
            raise ValueError("APNs requires an ES256 signing key.")
        self.team, self.key_id, self.topic = team, key_id, topic
        self.authorization = None
        self.created = 0
        self.client = httpx.Client(http2=True, follow_redirects=False, trust_env=False, timeout=4)
        self.network_error = httpx.RequestError

    def bearer(self):
        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.asymmetric import ec
        from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

        def b64(data):
            return base64.urlsafe_b64encode(data).rstrip(b"=")

        now = int(time.time())
        if self.authorization is None or now - self.created >= 2400:
            headers = json.dumps({"alg": "ES256", "kid": self.key_id}).encode()
            claims = json.dumps({"iss": self.team, "iat": now}).encode()
            body = b".".join((b64(headers), b64(claims)))
            left, right = decode_dss_signature(self.key.sign(body, ec.ECDSA(hashes.SHA256())))
            signature = left.to_bytes(32, "big") + right.to_bytes(32, "big")
            self.authorization = "Bearer " + (body + b"." + b64(signature)).decode("ascii")
            self.created = now
        return self.authorization

    def send(self, device, event):
        host = "api.sandbox.push.apple.com" if device["environment"] == "development" else "api.push.apple.com"
        key = hashlib.sha256("\n".join(event.delivery_target).encode()).hexdigest()
        headers = {
            "authorization": self.bearer(),
            "apns-topic": self.topic,
            "apns-push-type": "alert",
            "apns-expiration": str(int(time.time()) + 300),
            "apns-collapse-id": key,
        }
        payload = {
            "aps": {"alert": {"title": "Riptide", "body": event.preview or REASONS[event.reason]}, "sound": "default"},
            "workspace": event.workspace,
            "chat": event.chat,
        }
        if device.get("replyPreload") and event.reply_row is not None:
            payload["aps"]["mutable-content"] = 1
            payload["replyEventID"] = event.event_id
        try:
            response = self.client.post(f"https://{host}/3/device/{device['token']}", headers=headers, json=payload)
        except self.network_error:
            logging.getLogger(__name__).warning("APNs connection failed; delivery will be retried")
            return "retry"
        logging.getLogger(__name__).info("APNs delivery response: HTTP %d", response.status_code)
        if response.status_code == 200:
            return "sent"
        if response.status_code in (429, 500, 503):
            return "retry"
        try:
            reason = response.json().get("reason")
        except ValueError:
            reason = None
        if response.status_code == 410 or reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
            return "invalid"
        return "refused"

    def send_live_activity(self, device, event_kind, state_payload, *, alert=None):
        token = device.get("liveActivityToken")
        if not token or event_kind not in ("update", "end"):
            return "invalid"
        host = "api.sandbox.push.apple.com" if device["environment"] == "development" else "api.push.apple.com"
        now = int(time.time())
        headers = {
            "authorization": self.bearer(),
            "apns-topic": f"{self.topic}.push-type.liveactivity",
            "apns-push-type": "liveactivity",
            "apns-priority": "10" if (event_kind == "end" or alert) else "5",
            "apns-expiration": str(now + 300),
        }
        payload = fit_live_activity_payload(event_kind, state_payload, now, alert=alert)
        try:
            response = self.client.post(f"https://{host}/3/device/{token}", headers=headers, json=payload)
        except self.network_error:
            logging.getLogger(__name__).warning("APNs Live Activity connection failed")
            return "retry"
        logging.getLogger(__name__).info("APNs Live Activity response: HTTP %d", response.status_code)
        if response.status_code == 200:
            return "sent"
        if response.status_code in (429, 500, 503):
            return "retry"
        try:
            reason = response.json().get("reason")
        except ValueError:
            reason = None
        if response.status_code == 410 or reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
            return "invalid"
        return "refused"


class Relay(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, port, state, client_token, publisher_token):
        self.state, self.client_token, self.publisher_token = state, client_token, publisher_token
        self.state_lock = threading.RLock()
        super().__init__(("127.0.0.1", port), Handler)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(6)
        return connection, address

    def service_actions(self):
        with self.state_lock:
            self.state.flush()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, code, payload):
        body = json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def verify(self, expected):
        headers = self.headers.get_all("Authorization") or []
        allowed = len(headers) == 1 and hmac.compare_digest(headers[0].encode(), f"Bearer {expected}".encode())
        if not allowed:
            self.reply(401, {"ok": False})
        return allowed

    def do_GET(self):
        path, separator, query = self.path.partition("?")
        if path not in ("/v1/presence", "/v1/inbox"):
            self.reply(404, {"ok": False})
            return
        if not self.verify(self.server.client_token):
            return
        if separator:
            try:
                options = parse_qs(query, strict_parsing=True, max_num_fields=1)
                workspace, = options.get("workspace", [])
                if path != "/v1/presence" or not valid(workspace, WORKSPACE_ID):
                    raise ValueError("Invalid presence workspace.")
            except ValueError:
                self.reply(400, {"ok": False})
            else:
                with self.server.state_lock:
                    payload = self.server.state.effective_presence(workspace)
                self.reply(200, payload)
        else:
            with self.server.state_lock:
                payload = self.server.state.latest_presence() if path == "/v1/presence" else self.server.state.entries()
            self.reply(200, payload)

    def do_POST(self):
        handlers = {
            "/v1/devices": (self.server.client_token, self.server.state.register),
            "/v1/call-reply-mute": (self.server.client_token, self.server.state.update_call_reply_mute),
            "/v1/presence": (self.server.publisher_token, self.server.state.report_presence),
            "/v1/events": (self.server.publisher_token, self.server.state.publish),
        }
        chosen = handlers.get(self.path)
        if chosen is None:
            self.reply(404, {"ok": False})
            return
        token, handler = chosen
        if not self.verify(token):
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if not 0 < length <= 8192:
                raise ValueError("Invalid request length.")
            body = json.loads(self.rfile.read(length))
            if not isinstance(body, dict):
                raise ValueError("Expected an object.")
            with self.server.state_lock:
                handler(body)
        except (ValueError, TimeoutError):
            self.reply(400, {"ok": False})
        except (RuntimeError, OSError):
            self.reply(503, {"ok": False})
        else:
            self.reply(200, {"ok": True})


def main():
    parser = argparse.ArgumentParser(description="Single-user desktop presence and optional APNs relay, bound to loopback.")
    parser.add_argument("--port", type=int, default=8766)
    parser.add_argument("--client-token-file", required=True)
    parser.add_argument("--publisher-token-file", required=True)
    parser.add_argument("--device-file", type=Path)
    parser.add_argument("--apns-key-file")
    parser.add_argument("--apns-team")
    parser.add_argument("--apns-key-id")
    parser.add_argument("--apns-topic", default="app.riptide.client")
    args = parser.parse_args()
    client, publisher = token_from(args.client_token_file), token_from(args.publisher_token_file)
    if hmac.compare_digest(client, publisher):
        parser.error("Use different client and publisher credentials.")
    send = None
    send_live_activity = None
    if args.apns_key_file:
        if not all((args.apns_team, args.apns_key_id, args.device_file)):
            parser.error("APNs requires a team ID, key ID, and a device state file in a private directory.")
        apns = APNs(team=args.apns_team, key_id=args.apns_key_id, topic=args.apns_topic, key_file=args.apns_key_file)
        send = apns.send
        send_live_activity = apns.send_live_activity
    if args.device_file and args.device_file.parent.stat().st_mode & 0o077:
        parser.error("The device state directory must be private (mode 0700).")
    state = AttentionState(device_file=args.device_file, send=send, send_live_activity=send_live_activity)
    with Relay(args.port, state, client, publisher) as relay:
        print(f"Attention relay on 127.0.0.1:{relay.server_port}", flush=True)
        relay.serve_forever(poll_interval=1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass

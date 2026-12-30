"""Private push relay and read-only observer for a restricted Hermes SSH pairing."""

import argparse
import asyncio
from contextlib import asynccontextmanager
from dataclasses import replace
import hashlib
import json
import logging
import os
from pathlib import Path
import re
import shlex
import sys
import uuid

# Hermes may re-enter a script with runpy and isolated Python, which omits both
# the script directory and PYTHONPATH. Restore this release's trusted paths.
if __name__ == "__main__":
    host = Path(__file__).resolve().parent
    sys.path.insert(0, str(host))
    sys.path.insert(0, str(host.parent / "dependencies"))

from attention_relay import APNs, AttentionState, CHAT_ID, MAX_EVENTS, WORKSPACE_ID, reply_preview, valid
from hermes_reply_feed import HermesReplyFeed
from hermes_chrome_profile import owned_directory
from ssh_pairing_files import Edit, PROFILE, ed25519_keys, key_command, key_identity, lock_keys, read_owned


MAX_FRAME = 8192
MAX_REPLY_FRAME = 2 * 1024 * 1024
EVENT_ID = r"[A-Za-z0-9._:-]{1,160}"
REPLY_LIFETIME = 15 * 60
LEASE = 8 * 60 * 60
COMPLETE_GRACE = 60.0
MAX_WATCHES = 32
REPLY_POLL_INTERVAL = 3
LOG = logging.getLogger(__name__)


async def exchange(socket, request, *, reply=False):
    async with asyncio.timeout(4):
        reader, writer = await asyncio.open_unix_connection(socket, limit=MAX_REPLY_FRAME if reply else MAX_FRAME)
        try:
            writer.write(json.dumps(request).encode() + b"\n")
            await writer.drain()
            return json.loads(await reader.readline())
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass


def configure_reply_key(path, socket, scope, device, key):
    marker = "riptide-notification-" + hashlib.sha256(json.dumps([scope, device]).encode()).hexdigest()
    argv = [sys.executable, str(Path(__file__).with_name("ssh_acp.py").resolve()),
            "--attention-socket", str(socket), "--notification-device", device,
            "--workspace", scope["workspace"] if scope else "/"]
    if scope:
        argv.extend(["--attention-profile", scope["profile"]])
    with lock_keys(path):
        original, mode = read_owned(path)
        if original is None:
            raise ValueError("Missing restricted SSH key file.")
        lines = [line for line in original.decode().splitlines(keepends=True)
                 if (not line.startswith('restrict,command="') or line.rstrip().split()[-1] != marker)]
        source = "".join(lines)
        if key is not None:
            if not valid(key, r"ssh-ed25519 [A-Za-z0-9+/=]{50,100}"):
                raise ValueError("Invalid reply key.")
            key = " ".join(key_identity(key))
            if re.search(rf"(?:^|\s){re.escape(key)}(?=\s|$)", source, re.MULTILINE):
                raise ValueError("Reply key is already assigned.")
            command = shlex.join(argv).replace('"', r'\"')
            if any(char in command for char in "\r\n"):
                raise ValueError("Invalid reply command.")
            source += ("" if not source or source.endswith("\n") else "\n")
            source += f'restrict,command="{command}" {key} {marker}\n'
        Edit(path, original, source.encode(), mode).apply()


async def serve_channel(read_line, write_line, socket, scope=None, *, device=None, authorized_keys_path=None):
    """Handle one attention or notification-reply JSON exchange over a multiplexed or stdio channel."""
    try:
        raw = await asyncio.wait_for(read_line(), 5)
        if not raw:
            response = {"ok": False}
        else:
            request = json.loads(raw)
            if device is not None:
                if not isinstance(request, dict) or set(request) != {"chat", "eventID"}:
                    raise ValueError("Only alert reply lookup is allowed with this key.")
                request.update(operation="reply", device=device)
            elif (not isinstance(request, dict) or set(request) != {"operation", "body"}
                  or request["operation"] not in ("register", "call-reply-mute") or not isinstance(request["body"], dict)):
                raise ValueError("Only device registration and call reply mutes are allowed over this channel.")
            elif request["operation"] == "register":
                body = request["body"]
                key = body.pop("replyPreloadKey", None)
                preload = body.pop("supportsReplyPreload", None) is True
                body.pop("replyPreload", None)
                policy = body.get("policy", {})
                if preload:
                    if str(uuid.UUID(body["id"])) != body.get("workspace", "").lower():
                        raise ValueError("Registration must match its device ID.")
                    enabled = body.get("token") is not None and policy.get("replies") is True and policy.get("delivery") != "off"
                    keys_path = Path(authorized_keys_path) if authorized_keys_path is not None else (Path.home() / ".ssh" / "authorized_keys")
                    try:
                        await asyncio.to_thread(configure_reply_key, keys_path,
                                                socket, scope, body["id"], key if enabled else None)
                        body["replyPreload"] = enabled and key is not None
                    except (OSError, ValueError):
                        LOG.warning("Could not configure the notification reply key")
            if scope is not None:
                request["scope"] = scope
            response = await exchange(socket, request, reply=device is not None)
    except (OSError, ValueError, TypeError, AttributeError, KeyError, TimeoutError):
        response = {"ok": False}
    write_line(json.dumps(response, ensure_ascii=False).encode("utf-8") + b"\n")


async def serve_ssh(socket, scope=None, *, device=None):
    reader = asyncio.StreamReader(limit=MAX_FRAME)
    loop = asyncio.get_running_loop()
    transport, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    def write_stdout(line: bytes):
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()
    try:
        await serve_channel(reader.readline, write_stdout, socket, scope, device=device)
    finally:
        transport.close()


def _same_workspace(cwd, expected):
    if not isinstance(cwd, str) or not isinstance(expected, str):
        return False
    left = cwd.rstrip("/") or "/"
    right = expected.rstrip("/") or "/"
    if left == right:
        return True
    return (os.path.realpath(left).rstrip("/") or "/") == (os.path.realpath(right).rstrip("/") or "/")


def _is_cron_completion_note(row):
    if row.get("role") != "user" or row.get("display_kind") != "internal_notification":
        return False
    meta = row.get("display_metadata")
    if isinstance(meta, str):
        try:
            meta = json.loads(meta)
        except (ValueError, TypeError):
            return False
    notes = meta.get("completion_note") if isinstance(meta, dict) else None
    if not isinstance(notes, list):
        return False
    for entry in notes:
        if isinstance(entry, str):
            try:
                parsed = json.loads(entry)
            except (ValueError, TypeError):
                continue
            if isinstance(parsed, list) and parsed and parsed[0] == "cron":
                return True
    return False


def attention(event):
    kind, payload = event.get("type"), event.get("payload", {})
    if kind == "message.complete" and payload.get("status") == "complete":
        admission = payload.get("admission_id") or event.get("admission_id")
        return "reply", admission, "active", reply_preview(payload.get("text"))
    if kind == "cron.note" and payload.get("notification_category") != "diagnostic":
        admission = payload.get("admission_id") or event.get("admission_id")
        return "reply", admission, "active", reply_preview(payload.get("text"))
    if kind in ("approval.request", "approval.settled", "clarify.request", "clarify.settled"):
        control, stage = kind.split(".")
        preview = None
        if kind == "clarify.request":
            choices = payload.get("choices") or []
            if any(isinstance(choice, str) and choice.startswith("Approve purchase: pm_") for choice in choices):
                preview = reply_preview(payload.get("question"))
        return ("approval" if control == "approval" else "input", payload.get("prompt_id"),
                "active" if stage == "request" else "resolved", preview)
    return None


class HermesAttention:
    def __init__(self, state, connect, logical_id, workspace_path, reply_feed=None, *,
                 complete_grace=COMPLETE_GRACE):
        self.state = state
        self.connect = connect
        self.logical_id = logical_id
        self.workspace_path = workspace_path
        self.reply_feed = reply_feed
        self.complete_grace = max(0.0, float(complete_grace))
        self.state_lock = asyncio.Lock()
        self.watches = {}
        self.completed_watches = {}
        self.live_rows = {}

    async def request(self, request):
        if request == {"operation": "health"}:
            return True
        if request.get("operation") == "register":
            body = request.get("body")
            if not isinstance(body, dict) or not valid(body.get("workspace"), WORKSPACE_ID):
                return False
            async with self.state_lock:
                self.state.register(body)
                if self.reply_feed and not self.reply_alerts_enabled():
                    self.reply_feed.checkpoint.unlink(missing_ok=True)
            return True
        if request.get("operation") == "call-reply-mute":
            body = request.get("body")
            if not isinstance(body, dict) or body.get("id") != body.get("workspace"):
                return False
            async with self.state_lock:
                self.state.update_call_reply_mute(body)
            return True
        if request.get("operation") == "reply":
            return await self.read_reply(request)
        chat = request.get("chat")
        if request.get("operation") != "watch" or not valid(chat, CHAT_ID):
            return False
        async with self.state_lock:
            if not self.state.devices:
                return False
        existing = self.watches.get(chat)
        if existing:
            ready, _ = existing
        else:
            if len(self.watches) >= MAX_WATCHES:
                self._evict_completed_watch()
            if len(self.watches) >= MAX_WATCHES:
                return False
            ready = asyncio.get_running_loop().create_future()
            task = asyncio.create_task(self.watch(chat, ready))
            self.watches[chat] = (ready, task)
        return await asyncio.shield(ready)

    def _evict_completed_watch(self):
        while self.completed_watches:
            oldest = min(self.completed_watches, key=self.completed_watches.get)
            self.completed_watches.pop(oldest, None)
            entry = self.watches.pop(oldest, None)
            if entry is not None:
                _, task = entry
                if not task.done():
                    task.cancel()
                return True
        return False

    async def watch(self, chat, ready):
        try:
            async with asyncio.timeout(LEASE):
                async with self.connect() as gateway:
                    logical = await asyncio.to_thread(self.logical_id, chat)
                    session = logical
                    info = await gateway.rpc("session.info", session_id=session)
                    if not _same_workspace(info.get("cwd"), self.workspace_path):
                        return
                    snapshot = await gateway.rpc("session.resume", session_id=session, omit_messages=True)
                    session = snapshot.get("session_id") or session
                    ready.set_result(True)
                    title = info.get("title") or "Main Chat"
                    await self.record_live_phase(chat, "running", thread_title=title)
                    epoch = snapshot.get("replay_epoch")
                    sequence = snapshot.get("last_sequence", 0)
                    grace_deadline = None
                    loop = asyncio.get_running_loop()
                    while True:
                        # Once attached, the gateway owns the turn and this subscription
                        # stays alive until turn completion + short grace (not the 8h lease).
                        if grace_deadline is None:
                            frame = await gateway.events.get()
                        else:
                            remaining = grace_deadline - loop.time()
                            if remaining <= 0:
                                break
                            try:
                                frame = await asyncio.wait_for(gateway.events.get(), timeout=remaining)
                            except TimeoutError:
                                break
                        if isinstance(frame, Exception):
                            raise frame
                        event = frame.get("params", {})
                        if event.get("session_id") != session:
                            continue
                        event_epoch, event_sequence = event.get("replay_epoch"), event.get("seq")
                        if isinstance(event_epoch, str) and type(event_sequence) is int:
                            if event_epoch == epoch and event_sequence <= sequence:
                                continue
                            epoch, sequence = event_epoch, event_sequence
                        await self.update_live_from_event(chat, event, thread_title=title)
                        await self.publish(chat, event, gateway, reply_chat=logical if self.reply_feed else chat)
                        kind = event.get("type")
                        if kind == "message.complete":
                            if self.complete_grace <= 0:
                                break
                            now_loop = loop.time()
                            self.completed_watches[chat] = now_loop
                            grace_deadline = now_loop + self.complete_grace
                        elif kind in ("approval.request", "clarify.request", "turn.started", "message.delta"):
                            self.completed_watches.pop(chat, None)
                            grace_deadline = None
        except TimeoutError:
            pass
        except Exception as error:
            # Gateway failures may include provider content, so log only the type.
            LOG.warning("Hermes notification subscription ended (%s)", type(error).__name__)
        finally:
            if not ready.done():
                ready.set_result(False)
            self.completed_watches.pop(chat, None)
            current = self.watches.get(chat)
            if current is not None and current[0] is ready:
                self.watches.pop(chat, None)

    async def publish(self, chat, event, gateway, *, reply_chat=None):
        notification = attention(event)
        if not notification:
            return
        reason, event_id, disposition, preview = notification
        if not valid(event_id, EVENT_ID):
            return
        if event.get("type") == "cron.note":
            row = event["payload"].get("row_id")
        else:
            row = (event["payload"].get("persisted_turn") or {}).get("final_assistant_row_id") if reason == "reply" else None
        if reason == "reply" and preview is None:
            preview = reply_preview(await self.stored_reply(gateway, event["session_id"], row))
            if preview is None:
                return
        async with self.state_lock:
            target = (reply_chat or chat) if reason == "reply" else chat
            self.publish_to_devices(target, event_id, reason, disposition, preview, row)

    async def update_live_from_event(self, chat, event, *, thread_title="Main Chat"):
        kind, payload = event.get("type"), event.get("payload", {})
        if kind == "approval.request":
            phase = "waiting_for_approval"
        elif kind == "clarify.request":
            phase = "waiting_for_input"
        elif kind in ("approval.settled", "clarify.settled"):
            phase = "running"
        elif kind == "message.complete":
            phase = "completed" if payload.get("status") == "complete" else "failed"
        else:
            return
        await self.record_live_phase(chat, phase, thread_title=thread_title)

    async def record_live_phase(self, chat, phase, *, thread_title="Main Chat"):
        plans = []
        async with self.state_lock:
            previous = self.live_rows.get(chat)
            if previous and previous.get("phase") == phase:
                return
            self.live_rows[chat] = {
                "chat": chat,
                "projectTitle": "Hermes",
                "threadTitle": thread_title or "Main Chat",
                "phase": phase,
                "updatedAt": self.state.clock(),
            }
            if self.state.send_live_activity is None:
                return
            workspaces = {
                device["workspace"]
                for device in self.state.devices.values()
                if device.get("workspace") and device.get("liveActivityToken")
            }
            if not workspaces:
                return
            rows = list(self.live_rows.values())
            for workspace in workspaces:
                plan = self.state.snapshot_live_activity(workspace, rows)
                if plan is not None:
                    plans.append(plan)
        for event_kind, aggregate, targets in plans:
            results = []
            for device in targets:
                try:
                    outcome = await asyncio.to_thread(self.state.send_live_activity, device, event_kind, aggregate)
                except Exception:
                    outcome = "retry"
                results.append((device["id"], device.get("liveActivityToken"), outcome))
            async with self.state_lock:
                self.state.record_live_activity_outcomes(event_kind, results)

    def publish_to_devices(self, chat, event_id, reason, disposition, preview, row):
        workspaces = {device["workspace"] for device in self.state.devices.values()}
        for workspace in workspaces:
            self.state.publish({"workspace": workspace, "chat": chat, "reason": reason,
                                "eventID": event_id, "state": disposition, "preview": preview, "replyRow": row})

    def reply_alerts_enabled(self):
        return any(device["policy"]["replies"] for device in self.state.devices.values())

    async def poll_replies(self):
        completed_live = []
        async with self.state_lock:
            if not self.reply_alerts_enabled():
                self.reply_feed.checkpoint.unlink(missing_ok=True)
                return
            checkpoint, replies = await asyncio.to_thread(self.reply_feed.read)
            if checkpoint is None:
                return
            ids = set()
            for chat, event_id, preview, row in replies:
                if not valid(chat, CHAT_ID) or not valid(event_id, EVENT_ID):
                    continue
                if len(self.state.pending) + len(self.state.devices) > MAX_EVENTS:
                    return
                self.publish_to_devices(chat, event_id, "reply", "active", preview, row)
                ids.add(event_id)
                live_row = self.live_rows.get(chat)
                if live_row and live_row.get("phase") not in ("completed", "failed"):
                    completed_live.append((chat, live_row.get("threadTitle") or "Main Chat"))
            # Keep the old checkpoint while this batch is awaiting delivery or retry.
            # A restarted relay can then re-read the durable completions.
            if not any(item[0].reason == "reply" and item[0].event_id in ids for item in self.state.pending.values()):
                await asyncio.to_thread(self.reply_feed.save, checkpoint)
        for chat, thread_title in completed_live:
            await self.record_live_phase(chat, "completed", thread_title=thread_title)

    async def read_reply(self, request):
        device, chat, event_id = (request.get(key) for key in ("device", "chat", "eventID"))
        if not valid(chat, CHAT_ID) or not valid(event_id, EVENT_ID):
            return False
        async with self.state_lock:
            registration = self.state.devices.get(device)
            if not registration or not registration["replyPreload"] or not registration["policy"]["replies"]:
                return False
            item = self.state.reply_receipts.get((registration["workspace"], chat, "reply", event_id))
            if not item or not 0 <= self.state.clock() - item[1] <= REPLY_LIFETIME:
                return False
            row = item[0].reply_row
        if row is None:
            return False
        async with self.connect() as gateway:
            session = await asyncio.to_thread(self.logical_id, chat)
            info = await gateway.rpc("session.info", session_id=session)
            if not _same_workspace(info.get("cwd"), self.workspace_path):
                return False
            text = await self.stored_reply(gateway, session, row)
        async with self.state_lock:
            if self.state.devices.get(device) is not registration:
                return False
        return {"text": text} if reply_preview(text) else False

    @staticmethod
    async def stored_reply(gateway, session, row_id):
        # A final delivered during streaming can have an empty completion body.
        # The receipt names its exact stored row. Never fall back to an older assistant message.
        if type(row_id) is not int or row_id <= 0:
            return None
        try:
            async with asyncio.timeout(3):
                page = await gateway.rpc("session.transcript", session_id=session,
                                         order="latest", limit=20, inline_images=False)
        except Exception as error:
            LOG.warning("Hermes notification reply lookup failed (%s)", type(error).__name__)
            return None
        for row in page.get("rows", []):
            if row.get("row_id") == row_id and (row.get("role") == "assistant" or _is_cron_completion_note(row)):
                return row.get("text")
        return None

    async def flush(self):
        async with self.state_lock:
            batch = self.state.take_flush_batch()
        if not batch:
            return
        invalidated = set()
        for key, device, event, created, retries in batch:
            device_id, _ = key
            if device_id in invalidated:
                outcome = None
            else:
                try:
                    outcome = await asyncio.to_thread(self.state.send, device, event)
                except Exception:
                    outcome = "retry"
            async with self.state_lock:
                self.state.record_flush_outcome(key, event, created, retries, outcome)
            if outcome == "invalid":
                invalidated.add(device_id)


def paired_scopes(keys, socket):
    """Only retain background delivery for scopes with an existing host-authorized ACP key."""
    source, _ = read_owned(keys)
    source = source.decode() if source else ""
    scopes = set()
    for key in ed25519_keys(source):
        try:
            _, _, prefix, _, _ = key_command(source, key)
            if prefix.count("--attention-socket") != 1 or prefix.count("--workspace") != 1:
                continue
            if prefix[prefix.index("--attention-socket") + 1] != str(socket):
                continue
            workspace = prefix[prefix.index("--workspace") + 1]
            profile = prefix[prefix.index("--attention-profile") + 1] if "--attention-profile" in prefix else "default"
            scopes.add((profile, workspace))
        except (ValueError, IndexError):
            continue
    return sorted(scopes)


class HermesAttentionRouter:
    def __init__(self, state_dir, default_home, default_workspace, connect, logical_id, send, *,
                 send_live_activity=None, reply_feed=None):
        self.state_dir = state_dir
        self.default_home = default_home
        self.connect = connect
        self.logical_id = logical_id
        self.send = send
        self.send_live_activity = send_live_activity
        self.reply_feed = reply_feed
        self.default_scope = ("default", default_workspace)
        self.relays = {self.default_scope: self.make_relay(default_home, default_workspace, state_dir)}

    def make_relay(self, home, workspace, state_dir):
        state = AttentionState(
            send=self.send,
            send_live_activity=self.send_live_activity,
            device_file=state_dir / "devices.json",
        )

        def logical_id(chat):
            return self.logical_id(home, chat)

        feed = self.reply_feed(home, workspace, state_dir, logical_id) if self.reply_feed else None
        return HermesAttention(state, lambda: self.connect(home), logical_id, workspace, feed)

    def scope_directory(self, scope):
        if scope == self.default_scope:
            return self.state_dir
        return self.state_dir / hashlib.sha256(json.dumps(scope).encode()).hexdigest()

    def scope(self, value):
        if value is None:
            return self.default_scope, self.default_home
        if not isinstance(value, dict) or set(value) != {"profile", "workspace"}:
            raise ValueError("Invalid Hermes notification scope.")
        profile, workspace = value["profile"], value["workspace"]
        if (not isinstance(profile, str) or not PROFILE.fullmatch(profile)
                or not isinstance(workspace, str) or not Path(workspace).is_absolute()
                or not Path(workspace).is_dir()):
            raise ValueError("Invalid Hermes notification scope.")
        home = self.default_home
        if profile != "default":
            profiles = home / "profiles"
            owned_directory(profiles)
            home = profiles / profile
            owned_directory(home)
        return (profile, workspace), home

    def relay(self, scope, home):
        if scope not in self.relays:
            state_dir = self.scope_directory(scope)
            state_dir.mkdir(exist_ok=True, mode=0o700)
            owned_directory(state_dir)
            self.relays[scope] = self.make_relay(home, scope[1], state_dir)
        return self.relays[scope]

    async def request(self, request):
        operation = request.get("operation")
        if operation not in ("health", "register", "watch", "reply", "call-reply-mute"):
            return False
        scope, home = self.scope(request.get("scope"))
        if operation == "health":
            return True
        return await self.relay(scope, home).request({key: value for key, value in request.items() if key != "scope"})

    async def handle(self, reader, writer):
        ok = False
        try:
            request = json.loads(await asyncio.wait_for(reader.readline(), 5))
            ok = isinstance(request, dict) and await self.request(request)
        except (OSError, ValueError, TypeError, TimeoutError, RuntimeError):
            pass
        try:
            response = {"ok": bool(ok)}
            if isinstance(ok, dict):
                response.update(ok)
            data = json.dumps(response, ensure_ascii=False).encode()
            writer.write((data if len(data) < MAX_REPLY_FRAME else b'{"ok":false}') + b"\n")
            await writer.drain()
        except OSError:
            pass
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass

    async def scan_replies(self, keys, socket):
        scopes = await asyncio.to_thread(paired_scopes, keys, socket)
        for profile, workspace in scopes:
            try:
                scope, home = self.scope({"profile": profile, "workspace": workspace})
                await self.relay(scope, home).poll_replies()
            except Exception as error:
                LOG.warning("Hermes reply scan deferred (%s)", type(error).__name__)

    async def poll_replies(self, keys, socket):
        while True:
            try:
                await self.scan_replies(keys, socket)
            except (OSError, ValueError) as error:
                LOG.warning("Hermes notification pairings unavailable (%s)", type(error).__name__)
            await asyncio.sleep(REPLY_POLL_INTERVAL)

    async def flush(self):
        while True:
            await asyncio.sleep(0.5)
            # The APNs client is shared, so send through one scope at a time.
            for relay in list(self.relays.values()):
                await relay.flush()


async def run(args):
    sys.path.insert(0, str(args.hermes_source))
    sys._hermes_pin_default_home = True
    import hermes_bootstrap  # noqa: F401 - configures Hermes's installed dependencies
    from acp_adapter.catalog import logical_session_id
    from hermes_cli.gateway_client import connect_gateway
    from hermes_cli.gateway_runtime import discover_gateway_endpoint

    @asynccontextmanager
    async def connect(home):
        discovery = await asyncio.to_thread(discover_gateway_endpoint, home)
        if discovery.state != "ready" or discovery.endpoint is None:
            raise RuntimeError("The Hermes gateway is unavailable.")
        endpoint = discovery.endpoint
        if endpoint.control_home is None:
            endpoint = replace(endpoint, control_home=str(home))
        async with connect_gateway(endpoint=endpoint) as gateway:
            yield gateway

    sender = APNs(team=args.team, key_id=args.key_id, topic="app.riptide.client", key_file=args.key)
    relay = HermesAttentionRouter(args.state, args.profile, args.workspace, connect, logical_session_id, sender.send,
                                  send_live_activity=sender.send_live_activity, reply_feed=HermesReplyFeed)
    socket = args.state / "attention.sock"
    socket.unlink(missing_ok=True)
    server = await asyncio.start_unix_server(relay.handle, path=socket, limit=MAX_FRAME)
    async with server, asyncio.TaskGroup() as tasks:
        tasks.create_task(relay.flush())
        tasks.create_task(relay.poll_replies(Path.home() / ".ssh" / "authorized_keys", socket))
        tasks.create_task(server.serve_forever())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", required=True, type=Path)
    parser.add_argument("--profile", required=True, type=Path)
    parser.add_argument("--hermes-source", required=True, type=Path)
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--key", required=True, type=Path)
    parser.add_argument("--team", required=True)
    parser.add_argument("--key-id", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    if args.state.stat().st_mode & 0o077:
        parser.error("Use a private relay state directory.")
    os.environ["HERMES_HOME"] = str(args.profile)
    logging.basicConfig(level=logging.INFO)
    logging.getLogger("httpx").setLevel(logging.WARNING)  # The request URL contains the device token.
    asyncio.run(run(args))


if __name__ == "__main__":
    main()

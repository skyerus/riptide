"""Own a whole agent turn using standard ACP v1 over stdio."""

from base64 import b64decode
from binascii import Error as Base64Error
from contextlib import suppress
import hashlib
import json
import os
from queue import Empty, Full, Queue
import signal
import subprocess
from threading import Lock, Thread
import time

from .antigravity_media_recovery import could_be_recoverable_error_prefix


class ACPFailure(RuntimeError):
    def __init__(self, message, code=None):
        super().__init__(message)
        self.code = code


MODEL_CATEGORIES = ("model", "thought_level")
# Must exceed base64-encoded IMAGE_LIMIT (16 MiB raw -> ~21.33 MiB base64) + JSON-RPC framing.
MAX_ACP_LINE_BYTES = 24 * 1024 * 1024


def select_choices(option):
    return [
        choice for group in option.get("options") or []
        for choice in group.get("options", [group])
        if isinstance(choice.get("value"), str) and isinstance(choice.get("name"), str)
    ]


def model_options(session):
    return {
        option["category"]: {**option, "options": select_choices(option)}
        for option in session.get("configOptions") or []
        if option.get("type") == "select" and option.get("category") in MODEL_CATEGORIES
    }


MODEL_CATALOG_TTL_SECONDS = 900
MODEL_CATALOG_MAX_ENTRIES = 32
_MODEL_CATALOG_LOCK = Lock()
_MODEL_CATALOG_CACHE = {}
_MODEL_CATALOG_REFRESHING = set()
_MODEL_CATALOG_DISK_LOADED = False


def _disk_cache_path():
    return os.path.join(os.path.expanduser("~"), ".hermes", ".riptide-antigravity-models-cache.json")


def _disk_key_str(key):
    argv, settings = key
    return hashlib.sha256(json.dumps([list(argv), [list(pair) for pair in settings]], separators=(",", ":")).encode()).hexdigest()


def _load_disk_catalog_locked():
    global _MODEL_CATALOG_DISK_LOADED
    if _MODEL_CATALOG_DISK_LOADED:
        return
    _MODEL_CATALOG_DISK_LOADED = True
    path = _disk_cache_path()
    try:
        with open(path, "r", encoding="utf-8") as handle:
            raw = json.load(handle)
        if not isinstance(raw, dict):
            return
        now_wall = time.time()
        now_mono = time.monotonic()
        for entry in raw.values():
            if not isinstance(entry, dict):
                continue
            argv = entry.get("argv")
            settings = entry.get("settings")
            value = entry.get("value")
            saved_wall = entry.get("saved_at", 0)
            if not isinstance(argv, list) or not isinstance(settings, list) or not isinstance(value, dict):
                continue
            key = (tuple(argv), tuple(tuple(pair) for pair in settings))
            age = max(0.0, now_wall - float(saved_wall))
            _MODEL_CATALOG_CACHE[key] = (now_mono - age, value)
    except (OSError, ValueError, TypeError):
        pass


def _save_disk_catalog_locked():
    path = _disk_cache_path()
    now_wall = time.time()
    now_mono = time.monotonic()
    payload = {}
    for key, (cached_at, value) in _MODEL_CATALOG_CACHE.items():
        argv, settings = key
        payload[_disk_key_str(key)] = {
            "argv": list(argv),
            "settings": [list(pair) for pair in settings],
            "saved_at": now_wall - max(0.0, now_mono - cached_at),
            "value": value,
        }
    tmp = f"{path}.tmp.{os.getpid()}"
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        with suppress(OSError):
            os.unlink(tmp)


def _fetch_models(argv, workspace, settings):
    with ACPProcess(argv, workspace, lambda: False, lambda _: None, lambda _: None, timeout=8) as process:
        session = process.open_session([])
        return model_options(process.configure_models(session, dict(settings), allow_missing=True))


def _store_model_catalog(key, value):
    with _MODEL_CATALOG_LOCK:
        _MODEL_CATALOG_CACHE[key] = (time.monotonic(), value)
        while len(_MODEL_CATALOG_CACHE) > MODEL_CATALOG_MAX_ENTRIES:
            oldest_key = min(_MODEL_CATALOG_CACHE, key=lambda item: _MODEL_CATALOG_CACHE[item][0])
            _MODEL_CATALOG_CACHE.pop(oldest_key, None)
        _save_disk_catalog_locked()


def _refresh_models_in_background(key, workspace):
    argv, settings = key
    try:
        fresh = _fetch_models(argv, workspace, settings)
        _store_model_catalog(key, fresh)
    except (ACPFailure, OSError):
        pass
    finally:
        with _MODEL_CATALOG_LOCK:
            _MODEL_CATALOG_REFRESHING.discard(key)


def discover_models(argv, workspace, settings):
    # Catalog lookups never submit a prompt. Key by (argv, settings) — Antigravity's
    # model catalog is account-wide, not per workspace directory — and serve cached
    # results immediately (including across gateway restarts) with stale-while-revalidate.
    key = (tuple(argv), tuple(sorted(settings.items())))
    now = time.monotonic()
    should_refresh = False
    with _MODEL_CATALOG_LOCK:
        _load_disk_catalog_locked()
        entry = _MODEL_CATALOG_CACHE.get(key)
        if entry is not None:
            cached_at, cached_value = entry
            if now - cached_at >= MODEL_CATALOG_TTL_SECONDS and key not in _MODEL_CATALOG_REFRESHING:
                _MODEL_CATALOG_REFRESHING.add(key)
                should_refresh = True
    if entry is not None:
        if should_refresh:
            Thread(target=_refresh_models_in_background, args=(key, workspace), daemon=True).start()
        return cached_value
    fresh = _fetch_models(key[0], workspace, key[1])
    _store_model_catalog(key, fresh)
    return fresh


def approval_reply(options, decision):
    expected = {"once": "allow_once", "deny": "reject_once"}.get(decision)
    for opt in options:
        if expected and isinstance(opt, dict) and opt.get("kind") == expected and isinstance(opt.get("optionId"), str):
            return {"outcome": {"outcome": "selected", "optionId": opt["optionId"]}}
    return {"outcome": {"outcome": "cancelled"}}


def _steer_prompt_blocks(content):
    """Convert steer text or OpenAI multimodal content parts into ``(acp_blocks, record_text)``."""
    if isinstance(content, str):
        cleaned = content.strip()
        if not cleaned:
            return None, ""
        return [{"type": "text", "text": cleaned}], cleaned
    if not isinstance(content, list):
        return None, ""
    blocks = []
    record_texts = []
    for part in content:
        if not isinstance(part, dict):
            return None, ""
        kind = part.get("type")
        if kind == "text":
            raw_text = part.get("text")
            if not isinstance(raw_text, str):
                return None, ""
            cleaned = raw_text.strip()
            if cleaned:
                blocks.append({"type": "text", "text": cleaned})
                record_texts.append(cleaned)
            continue
        if kind == "image_url":
            url = (part.get("image_url") or {}).get("url", "") if isinstance(part.get("image_url"), dict) else ""
            header, sep, data = url.partition(",")
            if sep and header in {"data:image/png;base64", "data:image/jpeg;base64"} and len(data) <= 1400000:
                try:
                    b64decode(data, validate=True)
                except Base64Error:
                    return None, ""
                blocks.append({"type": "image", "mimeType": header[5:-7], "data": data})
                continue
        return None, ""
    if not blocks:
        return None, ""
    record_text = "\n".join(record_texts).strip() or "[Attached image]"
    return blocks, record_text


class ACPProcess:
    def __init__(self, argv, workspace, interrupted, update, approve, timeout=600,
                 max_turn_duration=3600, activity=None, skip_permissions=False, extra_env=None):
        self.argv = argv
        self.workspace = workspace
        self.interrupted = interrupted
        self.update = update
        self.approve = approve
        self.timeout = timeout
        self.max_turn_duration = max_turn_duration
        self.activity = activity
        self.skip_permissions = bool(skip_permissions)
        self.extra_env = dict(extra_env) if extra_env else {}
        self.frames = Queue(maxsize=64)
        self.next_id = 0
        self.session_id = None
        self.process = None
        self.reader = None
        self._session = None
        self._auto_mode_enabled = False
        self._idle = False
        self._idle_fault = False
        self._closing = False
        self._proc_lock = Lock()
        self._send_lock = Lock()
        self._prompt_lock = Lock()
        self._active_prompt_id = None
        self._superseded_prompt_ids = set()
        self._on_steer = None

    def _touch(self, description):
        if callable(self.activity):
            with suppress(Exception):
                self.activity(description)

    def is_alive(self):
        with self._proc_lock:
            proc = self.process
            reader = self.reader
        return (not self._idle_fault and not self._closing and proc is not None
                and proc.poll() is None
                and reader is not None and reader.is_alive())

    def set_idle(self, idle):
        self._idle = bool(idle)
        while True:
            try:
                frame = self.frames.get_nowait()
            except Empty:
                break
            if frame is None:
                self._idle_fault = True
                if not self._idle:
                    self.frames.put(None)
                break

    def rebind(self, *, interrupted, update, approve, activity=None, skip_permissions=None, on_steer=None):
        self.set_idle(False)
        self.interrupted = interrupted
        self.update = update
        self.approve = approve
        self.activity = activity
        if skip_permissions is not None:
            self.skip_permissions = bool(skip_permissions)
        with self._prompt_lock:
            self._on_steer = on_steer

    def set_steer_callback(self, on_steer):
        with self._prompt_lock:
            self._on_steer = on_steer

    def request_steer(self, content):
        """Steer an active Antigravity ACP turn by sending a concurrent ``session/prompt``."""
        blocks, record_text = _steer_prompt_blocks(content)
        if not blocks:
            return False
        with self._prompt_lock:
            if (self._active_prompt_id is None or self.session_id is None
                    or not self.is_alive() or self.interrupted()):
                return False
            previous_id = self._active_prompt_id
            self.next_id += 1
            steer_id = self.next_id
            try:
                self.send(
                    id=steer_id,
                    method="session/prompt",
                    params={"sessionId": self.session_id, "prompt": blocks},
                )
            except OSError:
                return False
            self._superseded_prompt_ids.add(previous_id)
            self._active_prompt_id = steer_id
            on_steer = self._on_steer
        self._touch("antigravity acp: steer")
        if callable(on_steer):
            with suppress(Exception):
                on_steer(record_text)
        return True

    def start(self):
        with self._proc_lock:
            if self.process is not None:
                return self
            self._closing = False
            env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "LANG": "C.UTF-8", "HOME": os.path.expanduser("~")}
            for key, value in self.extra_env.items():
                if value is not None:
                    env[str(key)] = str(value)
            proc = subprocess.Popen(
                self.argv, cwd=self.workspace, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, start_new_session=True,
                env=env,
            )
            self.process = proc
            reader = Thread(target=self._read, args=(proc,), daemon=True)
            self.reader = reader
            reader.start()
        return self

    def close(self):
        self._idle = False
        with self._prompt_lock:
            self._active_prompt_id = None
            self._superseded_prompt_ids.clear()
            self._on_steer = None
        with self._proc_lock:
            self._closing = True
            proc = self.process
            reader = self.reader
        if proc is None:
            return
        if proc.poll() is None:
            with suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                with suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
        if proc.stdin is not None:
            with suppress(OSError):
                proc.stdin.close()
        if reader is not None:
            reader.join(timeout=1)
        with self._proc_lock:
            if self.process is proc:
                self.process = None
            if self.reader is reader:
                self.reader = None
            self._session = None
            self._auto_mode_enabled = False

    def __enter__(self):
        return self.start()

    def __exit__(self, *_):
        self.close()

    def _read(self, proc=None):
        if proc is None:
            with self._proc_lock:
                proc = self.process
        if proc is None or proc.stdout is None:
            self._enqueue(None, proc)
            return
        with proc.stdout as stream:
            while line := stream.readline(MAX_ACP_LINE_BYTES + 1):
                if not line.endswith(b"\n"):
                    break
                if self._idle:
                    # Keep the pipe drained while parked between turns; if the server initiates
                    # a JSON-RPC request while no turn is active, retire this worker cleanly.
                    try:
                        pkt = json.loads(line)
                        if isinstance(pkt, dict) and "method" in pkt and "id" in pkt:
                            self._idle_fault = True
                            break
                    except ValueError:
                        self._idle_fault = True
                        break
                    continue
                if not self._enqueue(line, proc):
                    break
        self._enqueue(None, proc)

    def _enqueue(self, frame, proc=None):
        if proc is None:
            with self._proc_lock:
                proc = self.process
        while (not self._closing and proc is not None and proc.poll() is None) or not self.frames.full():
            try:
                self.frames.put(frame, timeout=0.1)
                return True
            except Full:
                if self._closing:
                    return False
                continue
        return False

    def send(self, **frame):
        payload = json.dumps({"jsonrpc": "2.0", **frame}, ensure_ascii=True).encode() + b"\n"
        with self._send_lock:
            with self._proc_lock:
                proc = self.process
            if proc is None or proc.stdin is None:
                raise OSError("Antigravity ACP stdin is closed")
            proc.stdin.write(payload)
            proc.stdin.flush()

    def call(self, method, params):
        renew_on_event = method == "session/prompt"
        with self._prompt_lock:
            self.next_id += 1
            request_id = self.next_id
            if renew_on_event:
                self._active_prompt_id = request_id
                self._superseded_prompt_ids.clear()
            self.send(id=request_id, method=method, params=params)
        started_at = time.monotonic()
        idle_deadline = started_at + self.timeout
        hard_deadline = (
            started_at + max(self.max_turn_duration, self.timeout)
            if renew_on_event else idle_deadline
        )
        try:
            while time.monotonic() < min(idle_deadline, hard_deadline):
                if self.interrupted():
                    if self.session_id is not None:
                        with suppress(OSError):
                            self.send(method="session/cancel", params={"sessionId": self.session_id})
                    raise InterruptedError()
                try:
                    line = self.frames.get(timeout=0.1)
                except Empty:
                    continue
                if line is None:
                    raise ACPFailure(f"Antigravity closed during {method}")
                try:
                    data = json.loads(line)
                except ValueError as exc:
                    raise ACPFailure("Antigravity returned invalid JSON") from exc
                if not isinstance(data, dict) or data.get("jsonrpc") != "2.0":
                    raise ACPFailure("Antigravity returned an invalid ACP message")
                if "method" in data:
                    if not isinstance(data.get("method"), str):
                        raise ACPFailure("Antigravity returned an invalid ACP method")
                    self._event(data)
                    if renew_on_event:
                        idle_deadline = time.monotonic() + self.timeout
                    continue
                if renew_on_event:
                    with self._prompt_lock:
                        if data.get("id") in self._superseded_prompt_ids:
                            self._superseded_prompt_ids.discard(data.get("id"))
                            idle_deadline = time.monotonic() + self.timeout
                            continue
                        if data.get("id") != self._active_prompt_id:
                            raise ACPFailure("Antigravity returned a different request ID")
                        self._active_prompt_id = None
                        self._superseded_prompt_ids.clear()
                elif data.get("id") != request_id:
                    raise ACPFailure("Antigravity returned a different request ID")
                if "error" in data:
                    err_obj = data["error"] if isinstance(data["error"], dict) else {}
                    code = err_obj.get("code")
                    if code == -32000:
                        raise ACPFailure("Google sign-in is required on the Antigravity host", code)
                    raise ACPFailure(f"Antigravity rejected {method} (ACP error {code})", code)
                if not isinstance(data.get("result"), dict):
                    raise ACPFailure("Antigravity returned an invalid ACP result")
                return data["result"]
            raise ACPFailure(f"Antigravity timed out during {method}")
        finally:
            if renew_on_event:
                with self._prompt_lock:
                    self._active_prompt_id = None
                    self._superseded_prompt_ids.clear()

    def _event(self, data):
        params = data.get("params") or {}
        method = data["method"]
        if method == "session/update" and params.get("sessionId") == self.session_id:
            update = params["update"]
            kind = update.get("sessionUpdate") if isinstance(update, dict) else None
            self._touch(f"antigravity acp: {kind or 'update'}")
            self.update(update)
        if "id" not in data:
            return
        if method == "session/request_permission" and self.session_id is not None and params.get("sessionId") == self.session_id:
            options = params.get("options") or []
            if self.skip_permissions:
                decision = "once" if not self.interrupted() else None
                self._touch("antigravity acp: auto-approved tool")
            else:
                self._touch("antigravity acp: waiting for approval")
                decision = self.approve(params.get("toolCall") or {}) if not self.interrupted() else None
                self._touch("antigravity acp: approval resolved")
            self.send(id=data["id"], result=approval_reply(options, decision))
            return
        self.send(id=data["id"], error={"code": -32601, "message": "ACP client operation unavailable."})

    def _enable_auto_mode(self, session):
        # ACP agents can expose execution modes as config options or session modes.
        for option in session.get("configOptions") or []:
            if option.get("category") != "mode" or option.get("type") != "select":
                continue
            if not any(
                choice.get("value") == "auto"
                for choice in select_choices(option)
            ):
                continue
            if option.get("currentValue") == "auto":
                return
            updated = self.call("session/set_config_option", {
                "sessionId": self.session_id, "configId": option["id"], "value": "auto",
            })
            if any(
                item.get("id") == option["id"] and item.get("currentValue") == "auto"
                for item in updated.get("configOptions") or []
            ):
                return
            raise ACPFailure("Antigravity did not confirm Auto mode")
        modes = session.get("modes") or {}
        if not any(mode.get("id") == "auto" for mode in modes.get("availableModes") or []):
            raise ACPFailure("Antigravity did not offer Auto mode for this account or host")
        if modes.get("currentModeId") != "auto":
            self.call("session/set_mode", {"sessionId": self.session_id, "modeId": "auto"})

    def open_session(self, servers, *, resume_session_id=None):
        hello = self.call("initialize", {
            "protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "Hermes ACP runtime"},
        })
        if hello.get("protocolVersion") != 1 or hello.get("agentInfo", {}).get("name") != "Antigravity ACP Server":
            raise ACPFailure("The configured launcher did not identify as Google's Antigravity ACP server")
        if resume_session_id:
            session = self.call("session/resume", {
                "sessionId": resume_session_id, "cwd": self.workspace, "mcpServers": servers,
            })
            self.session_id = session.get("sessionId") or resume_session_id
        else:
            session = self.call("session/new", {"cwd": self.workspace, "mcpServers": servers})
            self.session_id = session.get("sessionId")
        if not isinstance(self.session_id, str) or not self.session_id:
            raise ACPFailure("Antigravity did not open an ACP session")
        return session

    def configure_models(self, session, settings, *, allow_missing=False):
        for category in MODEL_CATEGORIES:
            if category not in settings:
                continue
            value = settings[category]
            option = model_options(session).get(category, {})
            if not any(choice["value"] == value for choice in option.get("options", [])):
                if allow_missing:
                    continue
                raise ACPFailure(f"The selected Antigravity {option.get('name', category)} is unavailable")
            if option.get("currentValue") == value:
                continue
            updated = self.call("session/set_config_option", {
                "sessionId": self.session_id, "configId": option["id"], "value": value,
            })
            if model_options(updated).get(category, {}).get("currentValue") != value:
                raise ACPFailure(f"Antigravity did not confirm the selected {option['name']}")
            session = {**session, **updated}
        return session

    def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
        if (self._session is not None and self.session_id
                and resume_session_id is not None and self.session_id == resume_session_id):
            session = self._session
        else:
            session = self.open_session(servers, resume_session_id=resume_session_id)
            self._session = session
            self._auto_mode_enabled = False
        if settings:
            session = self.configure_models(session, settings)
            self._session = session
        if not self.skip_permissions and not self._auto_mode_enabled:
            self._enable_auto_mode(session)
            self._auto_mode_enabled = True
        if before_prompt is not None:
            before_prompt()
        self._touch("antigravity acp: session/prompt")
        return self.call("session/prompt", {"sessionId": self.session_id, "prompt": blocks})["stopReason"]


class TurnOutput:
    """Translate events to Hermes's ordinary streaming and transcript surfaces."""

    def __init__(self, stream, started, finished, turn_id, compaction=None, *,
                 defer_poisoned_error=False, defer_recoverable_error=False):
        self.stream = stream
        self.started = started
        self.finished = finished
        self.turn_id = turn_id
        self.compaction = compaction
        self.text = []
        self.inline_images = []
        self.tools = {}
        self.compactions = {}
        self._lock = Lock()
        self._segments = []
        self._current_text = []
        self._has_steers = False
        self._defer_recoverable_error = bool(defer_poisoned_error or defer_recoverable_error)
        self._deferred_error_chunks = []
        self._streamed_any = False
        self._at_text_segment_start = True
        self._at_line_start = True

    def flush(self):
        with self._lock:
            pending = list(self._deferred_error_chunks)
            self._deferred_error_chunks.clear()
            if pending:
                self._streamed_any = True
                self._at_text_segment_start = False
        for chunk in pending:
            self.stream(chunk)

    def _emit_compaction(self, compaction_id, *, running, started_at_ms=None, completed_at_ms=None,
                         status=None, error=None):
        if not callable(self.compaction):
            return
        payload = {"type": "contextCompaction", "id": compaction_id, "running": running}
        if isinstance(started_at_ms, int) and started_at_ms > 0:
            payload["startedAtMs"] = started_at_ms
        if isinstance(completed_at_ms, int) and completed_at_ms > 0:
            payload["completedAtMs"] = completed_at_ms
        if status in {"failed", "cancelled"}:
            payload["status"] = status
        if isinstance(error, str) and error.strip():
            payload["error"] = error.strip()
        self.compaction(payload)

    def update(self, event):
        kind = event.get("sessionUpdate")
        if kind == "agent_message_chunk":
            content = event.get("content") or {}
            if content.get("type") == "image":
                encoded = content.get("data")
                if isinstance(encoded, str) and encoded:
                    with self._lock:
                        self.inline_images.append(encoded)
                return
            if content.get("type") == "text":
                text = content["text"]
                to_stream = []
                with self._lock:
                    self.text.append(text)
                    self._current_text.append(text)
                    if self._defer_recoverable_error and self._at_text_segment_start:
                        candidate = "".join(self._deferred_error_chunks) + text
                        if could_be_recoverable_error_prefix(candidate):
                            self._deferred_error_chunks.append(text)
                        else:
                            to_stream = list(self._deferred_error_chunks)
                            self._deferred_error_chunks.clear()
                            to_stream.append(text)
                            self._streamed_any = True
                            self._at_text_segment_start = False
                            self._at_line_start = text.endswith("\n")
                    elif self._defer_recoverable_error and (
                        self._deferred_error_chunks or self._at_line_start or text.startswith("\n")
                    ):
                        candidate = "".join(self._deferred_error_chunks) + text
                        if candidate.lstrip() and could_be_recoverable_error_prefix(candidate):
                            self._deferred_error_chunks.append(text)
                        else:
                            to_stream = list(self._deferred_error_chunks)
                            self._deferred_error_chunks.clear()
                            to_stream.append(text)
                            self._streamed_any = True
                            self._at_text_segment_start = False
                            self._at_line_start = text.endswith("\n")
                    else:
                        to_stream = [text]
                        self._streamed_any = True
                        self._at_text_segment_start = False
                        self._at_line_start = text.endswith("\n")
                for chunk in to_stream:
                    self.stream(chunk)
        if kind == "compaction_update":
            compaction_id = event.get("compactionId") or event.get("id")
            status = event.get("status")
            if isinstance(compaction_id, str) and compaction_id.strip():
                compaction_id = compaction_id.strip()
                meta = event.get("_meta") if isinstance(event.get("_meta"), dict) else {}
                now_ms = int(time.time() * 1000)
                if status == "in_progress":
                    start_ms = meta.get("startedAtMs") if type(meta.get("startedAtMs")) is int and meta["startedAtMs"] > 0 else now_ms
                    self.compactions.setdefault(compaction_id, start_ms)
                    self._emit_compaction(compaction_id, running=True, started_at_ms=self.compactions[compaction_id])
                elif status == "completed":
                    start_ms = self.compactions.pop(compaction_id, None) or (
                        meta.get("startedAtMs") if type(meta.get("startedAtMs")) is int and meta["startedAtMs"] > 0 else None
                    )
                    end_ms = meta.get("completedAtMs") if type(meta.get("completedAtMs")) is int and meta["completedAtMs"] > 0 else now_ms
                    self._emit_compaction(compaction_id, running=False, started_at_ms=start_ms, completed_at_ms=end_ms)
                elif status in {"failed", "cancelled"}:
                    start_ms = self.compactions.pop(compaction_id, None)
                    self._emit_compaction(compaction_id, running=False, started_at_ms=start_ms,
                                          status=status, error=event.get("error"))
        elif kind == "compaction_summary_chunk":
            compaction_id = event.get("compactionId") or event.get("id")
            if isinstance(compaction_id, str) and compaction_id.strip():
                compaction_id = compaction_id.strip()
                if compaction_id not in self.compactions:
                    start_ms = int(time.time() * 1000)
                    self.compactions[compaction_id] = start_ms
                    self._emit_compaction(compaction_id, running=True, started_at_ms=start_ms)
        if kind in {"tool_call", "tool_call_update"} and (wire_id := event.get("toolCallId")):
            self.flush()
            with self._lock:
                self._at_text_segment_start = True
                self._at_line_start = True
                tool = self.tools.get(wire_id)
                if tool is None:
                    stable_id = "acp_" + hashlib.sha256(f"{self.turn_id}:{wire_id}".encode()).hexdigest()[:24]
                    tool = self.tools[wire_id] = {"id": stable_id, "name": event.get("title") or "Antigravity tool",
                                                 "status": "pending"}
                    started_tool = (tool["id"], tool["name"])
                else:
                    started_tool = None
                status = event.get("status")
                if status in {"completed", "failed"} and tool["status"] not in {"completed", "failed"}:
                    tool["status"] = status
                    finished_tool = (tool["id"], tool["name"], status)
                else:
                    finished_tool = None
            if started_tool is not None:
                self.started(started_tool[0], started_tool[1], {})
            if finished_tool is not None:
                self.finished(finished_tool[0], finished_tool[1], {}, {"status": finished_tool[2]})

    def record_steer(self, text):
        cleaned = str(text or "").strip()
        if not cleaned:
            return
        self.flush()
        with self._lock:
            self._has_steers = True
            self._at_text_segment_start = True
            self._at_line_start = True
            if prior := "".join(self._current_text):
                self._segments.append({"role": "assistant", "content": prior})
                self._current_text.clear()
            self._segments.append({"role": "user", "content": cleaned})

    def rows(self):
        for tool in self.tools.values():
            yield {"role": "assistant", "content": None, "tool_calls": [
                {"id": tool["id"], "type": "function", "function": {"name": "antigravity_tool", "arguments": json.dumps({"title": tool["name"]})}}
            ]}
            yield {"role": "tool", "tool_call_id": tool["id"],
                   "content": json.dumps({"status": tool["status"]})}

    def projected_messages_and_final(self):
        with self._lock:
            rows = list(self.rows())
            if not self._has_steers:
                final_text = "".join(self.text)
                if final_text:
                    rows.append({"role": "assistant", "content": final_text})
                return rows, final_text
            rows.extend(self._segments)
            final_text = "".join(self._current_text)
            if final_text:
                rows.append({"role": "assistant", "content": final_text})
            return rows, final_text

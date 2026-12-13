#!/usr/bin/env python3
"""Interactive PTY terminal host for Riptide SSH sessions, scoped to the paired workspace."""

import asyncio
import codecs
from contextlib import suppress
from dataclasses import dataclass, field
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import pwd
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import termios
import time


MAX_LINE = 1024 * 1024
MAX_SESSIONS = 8
MAX_HISTORY_BYTES = 512 * 1024
DEFAULT_COLS = 80
DEFAULT_ROWS = 24
TERMINAL_ID_RE = re.compile(r"^[A-Za-z0-9._:-]{1,64}$")


def detect_host_platform() -> str:
    if sys.platform == "darwin":
        return "mac"
    if sys.platform.startswith("linux"):
        return "linux"
    if sys.platform in ("win32", "cygwin"):
        return "windows"
    return "unknown"


def resolve_shell(override: str | None = None) -> str:
    candidates: list[str] = []
    if override:
        candidates.append(override)
    env_shell = os.environ.get("SHELL")
    if env_shell:
        candidates.append(env_shell)
    with suppress(KeyError, OSError):
        pw_shell = pwd.getpwuid(os.getuid()).pw_shell
        if pw_shell:
            candidates.append(pw_shell)
    candidates.extend(("/bin/zsh", "/bin/bash", "/usr/bin/zsh", "/usr/bin/bash", "/bin/sh"))
    for candidate in candidates:
        resolved = candidate if os.path.isabs(candidate) else shutil.which(candidate)
        if resolved and os.path.isfile(resolved) and os.access(resolved, os.X_OK):
            return resolved
    return "/bin/sh"


def resolve_scoped_cwd(workspace: str, requested_cwd: str | None) -> str:
    root = os.path.realpath(workspace)
    if not requested_cwd:
        return root
    if not isinstance(requested_cwd, str) or "\x00" in requested_cwd:
        return root
    candidate = os.path.realpath(requested_cwd if os.path.isabs(requested_cwd) else os.path.join(root, requested_cwd))
    try:
        if os.path.commonpath([root, candidate]) == root and os.path.isdir(candidate):
            return candidate
    except ValueError:
        pass
    return root


def clamp_grid(cols: object, rows: object) -> tuple[int, int]:
    try:
        c = int(cols) if cols is not None else DEFAULT_COLS
    except (TypeError, ValueError):
        c = DEFAULT_COLS
    try:
        r = int(rows) if rows is not None else DEFAULT_ROWS
    except (TypeError, ValueError):
        r = DEFAULT_ROWS
    return max(1, min(500, c)), max(1, min(200, r))


def valid_terminal_id(raw: object) -> str | None:
    if not isinstance(raw, str):
        return None
    trimmed = raw.strip()
    if not trimmed or not TERMINAL_ID_RE.fullmatch(trimmed):
        return None
    return trimmed


def _set_winsize(fd: int, cols: int, rows: int) -> None:
    winsize = struct.pack("HHHH", rows, cols, 0, 0)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)


from collections import deque


class _HistoryBuffer:
    def __init__(self, limit: int = MAX_HISTORY_BYTES):
        self.limit = limit
        self._chunks: deque[bytes] = deque()
        self._size = 0

    def append(self, text: str) -> None:
        if not text:
            return
        raw = text.encode("utf-8", errors="replace")
        if len(raw) >= self.limit:
            trimmed = raw[-self.limit:]
            # Drop leading UTF-8 continuation bytes so history stays valid UTF-8.
            idx = 0
            while idx < len(trimmed) and (trimmed[idx] & 0xC0) == 0x80:
                idx += 1
            self._chunks = deque([trimmed[idx:]])
            self._size = len(self._chunks[0])
            return
        self._chunks.append(raw)
        self._size += len(raw)
        while self._size > self.limit and self._chunks:
            overflow = self._size - self.limit
            head = self._chunks[0]
            if len(head) <= overflow:
                self._chunks.popleft()
                self._size -= len(head)
            else:
                kept = head[overflow:]
                idx = 0
                while idx < len(kept) and (kept[idx] & 0xC0) == 0x80:
                    idx += 1
                kept = kept[idx:]
                self._chunks[0] = kept
                self._size -= len(head) - len(kept)
                break

    def clear(self) -> None:
        self._chunks.clear()
        self._size = 0

    def text(self) -> str:
        if not self._chunks:
            return ""
        return b"".join(self._chunks).decode("utf-8", errors="replace")


@dataclass
class TerminalSession:
    terminal_id: str
    cwd: str
    shell: str
    cols: int
    rows: int
    status: str = "running"
    exit_code: int | None = None
    updated_at: float = field(default_factory=time.time)
    master_fd: int | None = None
    process: subprocess.Popen | None = None
    decoder: codecs.IncrementalDecoder = field(
        default_factory=lambda: codecs.getincrementaldecoder("utf-8")("replace")
    )
    history: _HistoryBuffer = field(default_factory=_HistoryBuffer)
    write_queue: bytearray = field(default_factory=bytearray)
    writer_registered: bool = False
    reader_registered: bool = False
    closing: bool = False

    def has_running_subprocess(self) -> bool:
        if self.status != "running" or self.master_fd is None or self.process is None:
            return False
        try:
            fg = os.tcgetpgrp(self.master_fd)
            return fg > 0 and fg != self.process.pid
        except OSError:
            return False

    def summary(self) -> dict:
        return {
            "terminalId": self.terminal_id,
            "cwd": self.cwd,
            "shell": self.shell,
            "cols": self.cols,
            "rows": self.rows,
            "status": self.status,
            "exitCode": self.exit_code,
            "hasRunningSubprocess": self.has_running_subprocess(),
            "updatedAt": self.updated_at,
        }


class TerminalHost:
    def __init__(
        self,
        workspace: str,
        emit,
        *,
        shell: str | None = None,
        shell_args: tuple[str, ...] | None = None,
    ):
        self.workspace = os.path.realpath(workspace)
        self.emit = emit
        self.shell = resolve_shell(shell)
        self.shell_args = shell_args
        self.sessions: dict[str, TerminalSession] = {}
        self._loop: asyncio.AbstractEventLoop | None = None

    def _default_shell_argv(self, shell: str) -> list[str]:
        if self.shell_args is not None:
            return [shell, *self.shell_args]
        name = Path(shell).name
        if name in ("zsh", "bash", "fish"):
            return [shell, "-l"]
        return [shell]

    def list_sessions(self) -> list[dict]:
        return [
            session.summary()
            for session in sorted(self.sessions.values(), key=lambda item: item.updated_at, reverse=True)
        ]

    def _spawn(self, terminal_id: str, cwd: str, cols: int, rows: int) -> TerminalSession:
        master_fd, slave_fd = pty.openpty()
        try:
            _set_winsize(slave_fd, cols, rows)
            env = os.environ.copy()
            env["TERM"] = "xterm-256color"
            env["COLORTERM"] = "truecolor"
            env.setdefault("LANG", "en_US.UTF-8")
            env["PWD"] = cwd
            argv = self._default_shell_argv(self.shell)

            def _preexec():
                os.setsid()
                with suppress(OSError):
                    fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)

            proc = subprocess.Popen(
                argv,
                cwd=cwd,
                env=env,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                close_fds=True,
                preexec_fn=_preexec,
            )
        except Exception:
            with suppress(OSError):
                os.close(master_fd)
            raise
        finally:
            with suppress(OSError):
                os.close(slave_fd)

        os.set_blocking(master_fd, False)
        session = TerminalSession(
            terminal_id=terminal_id,
            cwd=cwd,
            shell=self.shell,
            cols=cols,
            rows=rows,
            status="running",
            master_fd=master_fd,
            process=proc,
        )
        assert self._loop is not None
        self._loop.add_reader(master_fd, self._on_pty_readable, session)
        session.reader_registered = True
        return session

    def _detach_io(self, session: TerminalSession) -> None:
        if session.master_fd is None:
            return
        fd = session.master_fd
        session.master_fd = None
        if self._loop is not None:
            if session.reader_registered:
                with suppress(Exception):
                    self._loop.remove_reader(fd)
                session.reader_registered = False
            if session.writer_registered:
                with suppress(Exception):
                    self._loop.remove_writer(fd)
                session.writer_registered = False
        session.write_queue.clear()
        with suppress(OSError):
            os.close(fd)

    def _terminate_process(self, proc: subprocess.Popen | None) -> int | None:
        if proc is None:
            return None
        code = proc.poll()
        if code is not None:
            return code
        for sig in (signal.SIGHUP, signal.SIGTERM):
            with suppress(ProcessLookupError, OSError):
                os.killpg(proc.pid, sig)
            deadline = time.monotonic() + 0.15
            while time.monotonic() < deadline:
                code = proc.poll()
                if code is not None:
                    return code
                time.sleep(0.02)
        with suppress(ProcessLookupError, OSError):
            os.killpg(proc.pid, signal.SIGKILL)
        with suppress(Exception):
            return proc.wait(timeout=0.5)
        return proc.poll()

    def _on_pty_readable(self, session: TerminalSession) -> None:
        fd = session.master_fd
        if fd is None:
            return
        chunks: list[bytes] = []
        eof = False
        for _ in range(16):
            try:
                data = os.read(fd, 16384)
            except BlockingIOError:
                break
            except OSError as exc:
                if exc.errno in (errno.EIO, errno.EBADF):
                    eof = True
                break
            if not data:
                eof = True
                break
            chunks.append(data)

        if chunks:
            text = session.decoder.decode(b"".join(chunks), final=False)
            if text:
                session.history.append(text)
                session.updated_at = time.time()
                self.emit({
                    "event": "output",
                    "terminalId": session.terminal_id,
                    "data": text,
                })

        if eof:
            tail = session.decoder.decode(b"", final=True)
            if tail:
                session.history.append(tail)
                self.emit({
                    "event": "output",
                    "terminalId": session.terminal_id,
                    "data": tail,
                })
            self._detach_io(session)
            if not session.closing:
                assert self._loop is not None
                self._loop.create_task(self._finalize_exit(session))

    async def _finalize_exit(self, session: TerminalSession) -> None:
        if session.closing or session.status == "exited":
            return
        code = None
        if session.process is not None:
            code = session.process.poll()
            if code is None:
                try:
                    code = await asyncio.wait_for(asyncio.to_thread(session.process.wait), timeout=1.0)
                except TimeoutError:
                    code = await asyncio.to_thread(self._terminate_process, session.process)
        session.status = "exited"
        session.exit_code = code if code is not None else 0
        session.updated_at = time.time()
        self.emit({
            "event": "exited",
            "terminalId": session.terminal_id,
            "exitCode": session.exit_code,
        })
        self.emit({"event": "sessions", "sessions": self.list_sessions()})

    def _flush_writes(self, session: TerminalSession) -> None:
        fd = session.master_fd
        if fd is None:
            return
        while session.write_queue:
            try:
                written = os.write(fd, bytes(session.write_queue))
            except BlockingIOError:
                break
            except OSError:
                session.write_queue.clear()
                break
            if written <= 0:
                break
            del session.write_queue[:written]
        if not session.write_queue and session.writer_registered and self._loop is not None:
            with suppress(Exception):
                self._loop.remove_writer(fd)
            session.writer_registered = False

    def _write_bytes(self, session: TerminalSession, payload: bytes) -> None:
        if not payload or session.master_fd is None or session.status != "running":
            return
        session.write_queue.extend(payload)
        self._flush_writes(session)
        if session.write_queue and not session.writer_registered and self._loop is not None and session.master_fd is not None:
            self._loop.add_writer(session.master_fd, self._flush_writes, session)
            session.writer_registered = True

    async def handle_command(self, message: dict) -> None:
        op = message.get("op")
        if op == "ping":
            self.emit({"event": "pong"})
            return
        if op == "list":
            self.emit({"event": "sessions", "sessions": self.list_sessions()})
            return

        terminal_id = valid_terminal_id(message.get("terminalId") or "default")
        if terminal_id is None:
            self.emit({"event": "error", "message": "Invalid terminal identifier."})
            return

        if op == "open":
            cols, rows = clamp_grid(message.get("cols"), message.get("rows"))
            restart = bool(message.get("restart"))
            cwd = resolve_scoped_cwd(self.workspace, message.get("cwd"))
            existing = self.sessions.get(terminal_id)
            if existing is not None and (restart or existing.status != "running"):
                existing.closing = True
                self._detach_io(existing)
                await asyncio.to_thread(self._terminate_process, existing.process)
                self.sessions.pop(terminal_id, None)
                existing = None

            if existing is None:
                if len(self.sessions) >= MAX_SESSIONS:
                    self.emit({
                        "event": "error",
                        "terminalId": terminal_id,
                        "message": f"Maximum of {MAX_SESSIONS} active terminals reached.",
                    })
                    return
                try:
                    existing = self._spawn(terminal_id, cwd, cols, rows)
                except OSError as exc:
                    self.emit({
                        "event": "error",
                        "terminalId": terminal_id,
                        "message": f"Failed to start shell: {exc}",
                    })
                    return
                self.sessions[terminal_id] = existing
            else:
                if (existing.cols, existing.rows) != (cols, rows) and existing.master_fd is not None:
                    existing.cols = cols
                    existing.rows = rows
                    with suppress(OSError):
                        _set_winsize(existing.master_fd, cols, rows)
                        if existing.process is not None:
                            os.killpg(existing.process.pid, signal.SIGWINCH)

            existing.updated_at = time.time()
            self.emit({
                "event": "snapshot",
                **existing.summary(),
                "history": existing.history.text(),
            })
            self.emit({"event": "sessions", "sessions": self.list_sessions()})
            return

        session = self.sessions.get(terminal_id)
        if session is None:
            if op == "close":
                self.emit({"event": "closed", "terminalId": terminal_id})
                self.emit({"event": "sessions", "sessions": self.list_sessions()})
                return
            self.emit({
                "event": "error",
                "terminalId": terminal_id,
                "message": "Terminal session is not open.",
            })
            return

        if op == "write":
            data = message.get("data")
            if not isinstance(data, str) or not data:
                return
            if session.status != "running" or session.master_fd is None:
                return
            session.updated_at = time.time()
            self._write_bytes(session, data.encode("utf-8", errors="ignore"))
            return

        if op == "resize":
            cols, rows = clamp_grid(message.get("cols"), message.get("rows"))
            if session.status != "running" or session.master_fd is None:
                return
            if (session.cols, session.rows) == (cols, rows):
                return
            session.cols = cols
            session.rows = rows
            with suppress(OSError):
                _set_winsize(session.master_fd, cols, rows)
                if session.process is not None:
                    os.killpg(session.process.pid, signal.SIGWINCH)
            return

        if op == "clear":
            session.history.clear()
            session.updated_at = time.time()
            self.emit({"event": "cleared", "terminalId": terminal_id})
            return

        if op == "close":
            session.closing = True
            self._detach_io(session)
            await asyncio.to_thread(self._terminate_process, session.process)
            self.sessions.pop(terminal_id, None)
            self.emit({"event": "closed", "terminalId": terminal_id})
            self.emit({"event": "sessions", "sessions": self.list_sessions()})
            return

        self.emit({
            "event": "error",
            "terminalId": terminal_id,
            "message": f"Unsupported terminal operation: {op}",
        })

    async def shutdown(self) -> None:
        sessions = list(self.sessions.values())
        self.sessions.clear()
        for session in sessions:
            session.closing = True
            self._detach_io(session)
        if sessions:
            await asyncio.gather(
                *(asyncio.to_thread(self._terminate_process, session.process) for session in sessions),
                return_exceptions=True,
            )

    async def serve(self, reader: asyncio.StreamReader) -> None:
        self._loop = asyncio.get_running_loop()
        self.emit({
            "event": "ready",
            "workspace": self.workspace,
            "hostPlatform": detect_host_platform(),
            "hostname": socket.gethostname(),
            "shell": self.shell,
            "sessions": self.list_sessions(),
        })
        try:
            while True:
                try:
                    raw = await reader.readline()
                except ValueError:
                    self.emit({"event": "error", "message": "Terminal command frame exceeded size limit."})
                    break
                if not raw:
                    break
                line = raw.strip()
                if not line:
                    continue
                try:
                    message = json.loads(line.decode("utf-8"))
                except (UnicodeDecodeError, json.JSONDecodeError):
                    self.emit({"event": "error", "message": "Malformed terminal command."})
                    continue
                if not isinstance(message, dict):
                    self.emit({"event": "error", "message": "Terminal command must be a JSON object."})
                    continue
                await self.handle_command(message)
        finally:
            await self.shutdown()


async def serve_stdio(workspace: str) -> None:
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_LINE)
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)

    def emit(payload: dict) -> None:
        try:
            sys.stdout.buffer.write(json.dumps(payload, separators=(",", ":")).encode("utf-8") + b"\n")
            sys.stdout.buffer.flush()
        except OSError:
            pass

    host = TerminalHost(workspace, emit)
    await host.serve(reader)


def main() -> int:
    if len(sys.argv) < 2 or not os.path.isabs(sys.argv[1]) or not os.path.isdir(sys.argv[1]):
        sys.stderr.write("An existing absolute workspace path is required.\n")
        return 1
    try:
        asyncio.run(serve_stdio(sys.argv[1]))
    except (KeyboardInterrupt, BrokenPipeError):
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

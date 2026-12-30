#!/usr/bin/env python3
"""Multiplexed binary TCP tunnel over SSH stdio for Riptide's native iOS browser."""

import asyncio
import contextlib
import ipaddress
import json
import os
import socket
import struct
import sys


HEADER = struct.Struct(">BII")
MSG_OPEN = 1
MSG_OPEN_OK = 2
MSG_OPEN_ERR = 3
MSG_DATA = 4
MSG_EOF = 5
MSG_RESET = 6
MSG_PING = 7
MSG_PONG = 8

MAX_FRAME = 128 * 1024
READ_CHUNK = 32 * 1024
MAX_STREAMS = 128
CONNECT_TIMEOUT = 10.0


def _allow_private_targets():
    return os.environ.get("RIPTIDE_PROXY_ALLOW_LOOPBACK") == "1"


def is_allowed_ip(address_text, *, allow_private=False):
    """Reject loopback, link-local, metadata, multicast, and private IPs unless explicitly enabled."""
    try:
        ip = ipaddress.ip_address(address_text)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    if allow_private:
        return True
    if (ip.is_loopback or ip.is_private or ip.is_link_local
            or ip.is_multicast or ip.is_unspecified or ip.is_reserved):
        return False
    return ip.is_global


def validate_target(host, port):
    if not isinstance(host, str):
        return None
    host = host.strip()
    if not host or len(host) > 255 or any(ord(c) <= 0x20 or ord(c) >= 0x7F for c in host):
        return None
    if type(port) is not int or not (1 <= port <= 65535):
        return None
    return host, port


async def resolve_and_connect(host, port, *, allow_private=False):
    loop = asyncio.get_running_loop()
    try:
        infos = await asyncio.wait_for(
            loop.getaddrinfo(host, port, type=socket.SOCK_STREAM),
            timeout=CONNECT_TIMEOUT,
        )
    except (OSError, TimeoutError):
        return None, "dns"

    candidates = []
    seen = set()
    for family, socktype, proto, _canon, sockaddr in infos:
        addr = sockaddr[0]
        if not is_allowed_ip(addr, allow_private=allow_private):
            continue
        key = (family, addr, port)
        if key not in seen:
            seen.add(key)
            candidates.append((family, addr, port))
    if not candidates:
        return None, "blocked"

    last_err = "unreachable"
    for family, addr, port in candidates[:4]:
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(addr, port, family=family),
                timeout=CONNECT_TIMEOUT,
            )
            sock = writer.get_extra_info("socket")
            if sock is not None:
                with contextlib.suppress(OSError):
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            return (reader, writer), None
        except TimeoutError:
            last_err = "timeout"
        except ConnectionRefusedError:
            last_err = "refused"
        except OSError:
            last_err = "unreachable"
    return None, last_err


class ProxySession:
    def __init__(self, reader, writer, *, allow_private=False):
        self.reader = reader
        self.writer = writer
        self.allow_private = allow_private
        self.streams = {}  # stream_id -> (writer, pump_task, send_queue, write_task)
        self.opening = set()
        self.write_lock = asyncio.Lock()
        self.closed = False

    async def send_frame(self, msg_type, stream_id, payload=b""):
        if self.closed:
            return
        frame = HEADER.pack(msg_type, stream_id, len(payload)) + payload
        async with self.write_lock:
            if self.closed:
                return
            self.writer.write(frame)
            await self.writer.drain()

    async def _pump_remote(self, stream_id, remote_reader):
        try:
            while not self.closed:
                chunk = await remote_reader.read(READ_CHUNK)
                if not chunk:
                    await self.send_frame(MSG_EOF, stream_id)
                    break
                await self.send_frame(MSG_DATA, stream_id, chunk)
        except (OSError, asyncio.CancelledError):
            with contextlib.suppress(Exception):
                if not self.closed:
                    await self.send_frame(MSG_RESET, stream_id)
        finally:
            self._drop_stream(stream_id, close_writer=True)

    async def _write_remote(self, stream_id, remote_writer, send_queue):
        try:
            while not self.closed:
                item = await send_queue.get()
                if item is None:
                    with contextlib.suppress(OSError, NotImplementedError):
                        if remote_writer.can_write_eof():
                            remote_writer.write_eof()
                    break
                remote_writer.write(item)
                await remote_writer.drain()
        except (OSError, asyncio.CancelledError):
            with contextlib.suppress(Exception):
                if not self.closed and stream_id in self.streams:
                    self._drop_stream(stream_id, close_writer=True, cancel_task=True)
                    await self.send_frame(MSG_RESET, stream_id)

    def _drop_stream(self, stream_id, *, close_writer=True, cancel_task=False):
        entry = self.streams.pop(stream_id, None)
        self.opening.discard(stream_id)
        if not entry:
            return
        remote_writer, task, _send_queue, write_task = entry
        if cancel_task and task is not None and not task.done():
            task.cancel()
        if write_task is not None and not write_task.done():
            write_task.cancel()
        if close_writer and remote_writer is not None:
            with contextlib.suppress(Exception):
                remote_writer.close()

    async def _handle_open(self, stream_id, payload):
        try:
            if len(self.streams) + len(self.opening) > MAX_STREAMS:
                await self.send_frame(MSG_OPEN_ERR, stream_id, b"limit")
                return
            try:
                spec = json.loads(payload.decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                await self.send_frame(MSG_OPEN_ERR, stream_id, b"invalid")
                return
            target = validate_target(spec.get("host"), spec.get("port")) if isinstance(spec, dict) else None
            if target is None:
                await self.send_frame(MSG_OPEN_ERR, stream_id, b"invalid")
                return
            host, port = target
            conn, err = await resolve_and_connect(host, port, allow_private=self.allow_private)
            if conn is None or self.closed or stream_id not in self.opening:
                if conn is not None:
                    conn[1].close()
                if not self.closed and stream_id in self.opening:
                    await self.send_frame(MSG_OPEN_ERR, stream_id, (err or "unreachable").encode("ascii"))
                return
            remote_reader, remote_writer = conn
            send_queue = asyncio.Queue(maxsize=64)
            task = asyncio.create_task(self._pump_remote(stream_id, remote_reader))
            write_task = asyncio.create_task(self._write_remote(stream_id, remote_writer, send_queue))
            self.streams[stream_id] = (remote_writer, task, send_queue, write_task)
            self.opening.discard(stream_id)
            await self.send_frame(MSG_OPEN_OK, stream_id)
        except asyncio.CancelledError:
            raise
        except Exception:
            with contextlib.suppress(Exception):
                await self.send_frame(MSG_OPEN_ERR, stream_id, b"unreachable")
        finally:
            self.opening.discard(stream_id)

    async def run(self):
        open_tasks = set()
        try:
            while True:
                try:
                    raw_header = await self.reader.readexactly(HEADER.size)
                except asyncio.IncompleteReadError:
                    break
                msg_type, stream_id, length = HEADER.unpack(raw_header)
                if length > MAX_FRAME:
                    break
                payload = await self.reader.readexactly(length) if length else b""
                if msg_type == MSG_PING:
                    await self.send_frame(MSG_PONG, stream_id, payload)
                elif msg_type == MSG_OPEN:
                    if stream_id in self.streams or stream_id in self.opening:
                        await self.send_frame(MSG_OPEN_ERR, stream_id, b"duplicate")
                        continue
                    if len(self.streams) + len(self.opening) >= MAX_STREAMS:
                        await self.send_frame(MSG_OPEN_ERR, stream_id, b"limit")
                        continue
                    self.opening.add(stream_id)
                    task = asyncio.create_task(self._handle_open(stream_id, payload))
                    open_tasks.add(task)
                    task.add_done_callback(open_tasks.discard)
                elif msg_type == MSG_DATA:
                    entry = self.streams.get(stream_id)
                    if entry:
                        send_queue = entry[2]
                        try:
                            send_queue.put_nowait(payload)
                        except asyncio.QueueFull:
                            self._drop_stream(stream_id, close_writer=True, cancel_task=True)
                            await self.send_frame(MSG_RESET, stream_id)
                elif msg_type == MSG_EOF:
                    entry = self.streams.get(stream_id)
                    if entry:
                        send_queue = entry[2]
                        with contextlib.suppress(asyncio.QueueFull):
                            send_queue.put_nowait(None)
                elif msg_type == MSG_RESET:
                    self._drop_stream(stream_id, close_writer=True, cancel_task=True)
        finally:
            self.closed = True
            for task in list(open_tasks):
                task.cancel()
            for sid in list(self.streams):
                self._drop_stream(sid, close_writer=True, cancel_task=True)
            if open_tasks:
                await asyncio.gather(*open_tasks, return_exceptions=True)


class _StdoutProtocol(asyncio.BaseProtocol):
    def __init__(self):
        self.can_write = asyncio.Event()
        self.can_write.set()
        self.closed = False

    def pause_writing(self):
        self.can_write.clear()

    def resume_writing(self):
        self.can_write.set()

    def connection_lost(self, exc):
        self.closed = True
        self.can_write.set()


class _StdoutWriter:
    def __init__(self, transport, protocol=None):
        self.transport = transport
        self.protocol = protocol

    def write(self, data):
        self.transport.write(data)

    async def drain(self):
        if self.protocol is not None:
            await self.protocol.can_write.wait()
            if self.protocol.closed:
                raise ConnectionResetError("stdout closed")
        else:
            await asyncio.sleep(0)


async def serve_stdio():
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_FRAME * 2)
    stdin_transport, _ = await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer
    )
    stdout_protocol = _StdoutProtocol()
    stdout_transport, _ = await loop.connect_write_pipe(
        lambda: stdout_protocol, sys.stdout.buffer
    )
    session = ProxySession(
        reader,
        _StdoutWriter(stdout_transport, stdout_protocol),
        allow_private=_allow_private_targets(),
    )
    try:
        await session.run()
    finally:
        with contextlib.suppress(Exception):
            stdin_transport.close()
        with contextlib.suppress(Exception):
            stdout_transport.close()


if __name__ == "__main__":
    with contextlib.suppress(KeyboardInterrupt):
        asyncio.run(serve_stdio())

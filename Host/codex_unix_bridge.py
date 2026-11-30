#!/usr/bin/env python3
"""Connect private Riptide WebSockets to an existing Codex App Server."""

import argparse
import asyncio
import hmac
import os
import re
import socket
import stat
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed, WebSocketException


ROUTE = "/codex"
MAX_MESSAGE = 16 * 1024 * 1024  # Includes base64 and JSON overhead for an 8 MiB Riptide attachment.
MAX_CLIENTS = 16
OPEN_TIMEOUT = 5
WS_OPTIONS = dict(max_size=MAX_MESSAGE, max_queue=2, open_timeout=OPEN_TIMEOUT,
                  close_timeout=3, compression=None)


def trusted_path(path):
    if not path.is_absolute() or not path.name:
        raise ValueError("Use an absolute path to the file or socket.")
    parent = path.parent.resolve(strict=True)
    for directory in (parent, *parent.parents):
        info = directory.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, os.geteuid())
                or (info.st_mode & 0o022 and not info.st_mode & stat.S_ISVTX)):
            raise ValueError("File and socket directories must be controlled by the owner or root.")
    return parent / path.name


def read_token(path):
    path = trusted_path(path)
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags), "rb") as token_file:
        info = os.fstat(token_file.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("Use a regular mode-0600 capability-token file owned by the bridge user.")
        data = token_file.read(4099)
    if len(data) > 4098 or not re.fullmatch(rb"[a-zA-Z0-9_.~+/=\-]{32,4096}\r?\n?", data):
        raise ValueError("Expected a valid Riptide capability token.")
    return data.rstrip(b"\r\n")


def checked_socket(path):
    info = path.lstat()
    if info.st_uid != os.geteuid():
        raise ValueError("The App Server socket must belong to the bridge user.")
    if stat.S_ISLNK(info.st_mode):
        # Codex publishes an owner-controlled rendezvous symlink to a short socket path.
        destination = path.readlink()
        path = trusted_path(path.parent / destination)
        info = path.lstat()
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("Use a mode-0600 App Server Unix socket owned by the bridge user.")
    return path


async def forward(source, destination):
    async for message in source:
        if not isinstance(message, str):
            return 1003, "App Server uses text messages"
        await destination.send(message)
    return 1000, ""


async def relay_messages(phone, upstream):
    pumps = [asyncio.create_task(forward(phone, upstream)), asyncio.create_task(forward(upstream, phone))]
    try:
        done, _ = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
        return next(iter(done)).result()
    except ConnectionClosed as error:
        if any(frame and frame.code == 1009 for frame in (error.sent, error.rcvd)):
            return 1009, "App Server message too large"
        return 1011, "App Server connection closed"
    finally:
        for pump in pumps:
            pump.cancel()
        await asyncio.gather(*pumps, return_exceptions=True)


def bridge_server(port, token, socket_path):
    socket_path = trusted_path(socket_path)
    checked_socket(socket_path)
    expected = b"Bearer " + token
    active = set()

    def authenticate(connection, request):
        if request.path != ROUTE:
            return connection.respond(HTTPStatus.NOT_FOUND, "Not found\n")
        if request.headers.get_all("Origin"):
            return connection.respond(HTTPStatus.FORBIDDEN, "Browser origins are not accepted\n")
        values = request.headers.get_all("Authorization")
        if len(values) != 1 or not hmac.compare_digest(values[0].encode("utf-8", "surrogateescape"), expected):
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Pairing token required\n")
        if len(active) >= MAX_CLIENTS:
            return connection.respond(HTTPStatus.SERVICE_UNAVAILABLE, "Codex bridge is busy\n")
        return None

    async def relay(phone):
        if len(active) >= MAX_CLIENTS:
            await phone.close(1013, "Codex bridge is busy")
            return
        active.add(phone)
        try:
            destination = checked_socket(socket_path)
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                client.setblocking(False)
                await asyncio.wait_for(asyncio.get_running_loop().sock_connect(client, str(destination)), OPEN_TIMEOUT)
                # Supplying a connected socket also prevents websockets from following redirects.
                async with connect("ws://localhost/", sock=client, proxy=None, **WS_OPTIONS) as upstream:
                    code, reason = await relay_messages(phone, upstream)
                    await asyncio.gather(phone.close(code, reason), upstream.close(code, reason))
        except (OSError, ValueError, TimeoutError, WebSocketException):
            await phone.close(1011, "App Server unavailable")
        finally:
            active.discard(phone)

    return serve(relay, "127.0.0.1", port, process_request=authenticate, **WS_OPTIONS)


async def run(port, token_file, socket_path):
    async with bridge_server(port, read_token(token_file), socket_path) as bridge:
        print(f"Codex bridge on 127.0.0.1:{bridge.sockets[0].getsockname()[1]}{ROUTE}", flush=True)
        await bridge.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Connect private Riptide WebSockets to an existing Codex App Server.")
    parser.add_argument("--port", required=True, type=int)
    parser.add_argument("--token-file", required=True, type=Path)
    parser.add_argument("--socket", required=True, type=Path)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Choose a loopback port between 1 and 65535.")
    try:
        asyncio.run(run(args.port, args.token_file, args.socket))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError) as error:
        parser.exit(1, f"Codex bridge could not start: {error}\n")

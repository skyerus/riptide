#!/usr/bin/env python3
"""Connect private Riptide WebSockets to an existing Codex App Server."""

import argparse
import asyncio
import hmac
import json
import os
import re
import socket
import sqlite3
import stat
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed, WebSocketException

from codex_device_pairing import DeviceStore, PAIR_ROUTE, ROUTE, credential_hash, display_name
from codex_dictation import MAX_REQUEST as MAX_DICTATION_REQUEST, reply as dictation_reply


MAX_MESSAGE = 16 * 1024 * 1024  # Includes base64 and JSON overhead for an 8 MiB Riptide attachment.
MAX_CLIENTS = 16
MAX_PAIR_MESSAGE = 2048
DICTATION_ROUTE = "/riptide-dictation"
REVOCATION_INTERVAL = 0.5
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


async def pair_device(phone, store, invitation_hash, legacy_hash):
    try:
        message = await asyncio.wait_for(phone.recv(), OPEN_TIMEOUT)
        fields = json.loads(message) if isinstance(message, str) and len(message.encode()) <= MAX_PAIR_MESSAGE else None
        accepted = False
        if (isinstance(fields, dict) and fields.keys() == {"protocol", "deviceName", "deviceCredential"}
                and type(fields["protocol"]) is int and fields["protocol"] == 1):
            device_hash = credential_hash(fields["deviceCredential"])
            if device_hash is not None and device_hash != legacy_hash:
                accepted = store.redeem(invitation_hash, device_hash, display_name(fields["deviceName"]))
    except ConnectionClosed:
        return
    except (ValueError, RecursionError, TimeoutError, sqlite3.Error):
        accepted = False
    await phone.send('{"ok":true}' if accepted else '{"ok":false}')


async def monitor_device(store, device_hash):
    while store.active(device_hash):
        await asyncio.sleep(REVOCATION_INTERVAL)


async def relay_to_app_server(phone, socket_path):
    destination = checked_socket(socket_path)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.setblocking(False)
        await asyncio.wait_for(asyncio.get_running_loop().sock_connect(client, str(destination)), OPEN_TIMEOUT)
        # Supplying a connected socket also prevents websockets from following redirects.
        async with connect("ws://localhost/", sock=client, proxy=None, **WS_OPTIONS) as upstream:
            code, reason = await relay_messages(phone, upstream)
            await asyncio.gather(phone.close(code, reason), upstream.close(code, reason))


async def serve_dictation(phone, auth_file):
    frame = await asyncio.wait_for(phone.recv(), timeout=OPEN_TIMEOUT)
    reply = await dictation_reply(frame, auth_file) if isinstance(frame, str) else {"error": "invalidAudio"}
    await phone.send(json.dumps(reply))


async def relay_for_device(phone, store, device_hash, action):
    if not store.active(device_hash):
        await phone.close(1008, "Device access revoked")
        return
    watcher = asyncio.create_task(monitor_device(store, device_hash))
    relay = asyncio.create_task(action())
    try:
        done, _ = await asyncio.wait((watcher, relay), return_when=asyncio.FIRST_COMPLETED)
        if watcher in done:
            watcher.result()
            relay.cancel()
            await phone.close(1008, "Device access revoked")
        else:
            relay.result()
    finally:
        watcher.cancel()
        relay.cancel()
        await asyncio.gather(watcher, relay, return_exceptions=True)


def bridge_server(port, token, socket_path, device_store=None, dictation_auth=None):
    if token is None and device_store is None:
        raise ValueError("Configure a token file or a device store.")
    socket_path = trusted_path(socket_path)
    checked_socket(socket_path)
    expected = b"Bearer " + token if token is not None else None
    legacy_hash = credential_hash(token.decode("ascii")) if token is not None else None
    active = set()

    def authenticate(connection, request):
        is_pair = request.path == PAIR_ROUTE and device_store is not None
        is_dictation = request.path == DICTATION_ROUTE and dictation_auth is not None
        if request.path != ROUTE and not is_pair and not is_dictation:
            return connection.respond(HTTPStatus.NOT_FOUND, "Not found\n")
        if request.headers.get_all("Origin"):
            return connection.respond(HTTPStatus.FORBIDDEN, "Browser origins are not accepted\n")
        values = request.headers.get_all("Authorization")
        presented = values[0] if len(values) == 1 else ""
        digest = credential_hash(presented.removeprefix("Bearer ")) if presented.startswith("Bearer ") else None
        legacy = expected is not None and hmac.compare_digest(presented.encode("utf-8", "surrogateescape"), expected)
        try:
            if is_pair:
                authorized = digest is not None and not legacy and device_store.accepts_invitation(digest)
            else:
                authorized = legacy or (digest is not None and device_store is not None and device_store.active(digest))
        except sqlite3.Error:
            return connection.respond(HTTPStatus.SERVICE_UNAVAILABLE, "Codex bridge unavailable\n")
        if not authorized:
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Pairing token required\n")
        if len(active) >= MAX_CLIENTS:
            return connection.respond(HTTPStatus.SERVICE_UNAVAILABLE, "Codex bridge is busy\n")
        if is_pair:
            connection.protocol.max_size = min(connection.protocol.max_size, MAX_PAIR_MESSAGE)
        elif is_dictation:
            connection.protocol.max_size = min(connection.protocol.max_size, MAX_DICTATION_REQUEST)
        connection.riptide_credential = None if legacy else digest
        return None

    async def handle(phone):
        if len(active) >= MAX_CLIENTS:
            await phone.close(1013, "Codex bridge is busy")
            return
        active.add(phone)
        try:
            if phone.request.path == PAIR_ROUTE:
                await pair_device(phone, device_store, phone.riptide_credential, legacy_hash)
            else:
                def action():
                    if phone.request.path == DICTATION_ROUTE:
                        return serve_dictation(phone, dictation_auth)
                    return relay_to_app_server(phone, socket_path)

                if phone.riptide_credential is None:
                    await action()
                else:
                    await relay_for_device(phone, device_store, phone.riptide_credential, action)
        except ConnectionClosed:
            pass
        except sqlite3.Error:
            await phone.close(1011, "Codex bridge unavailable")
        except (OSError, ValueError, TimeoutError, WebSocketException):
            await phone.close(1011, "App Server unavailable")
        finally:
            active.discard(phone)

    return serve(handle, "127.0.0.1", port, process_request=authenticate, **WS_OPTIONS)


async def run(port, token_file, socket_path, device_store_path=None, dictation_auth=None):
    token = read_token(token_file) if token_file is not None else None
    device_store = DeviceStore(device_store_path) if device_store_path is not None else None
    async with bridge_server(port, token, socket_path, device_store, dictation_auth) as bridge:
        print(f"Codex bridge on 127.0.0.1:{bridge.sockets[0].getsockname()[1]}{ROUTE}", flush=True)
        await bridge.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Connect private Riptide WebSockets to an existing Codex App Server.")
    parser.add_argument("--port", required=True, type=int)
    parser.add_argument("--token-file", type=Path)
    parser.add_argument("--device-store", type=Path)
    parser.add_argument("--socket", required=True, type=Path)
    parser.add_argument("--dictation-auth", type=Path, help="Enable dictation using this host’s Codex auth file.")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Choose a loopback port between 1 and 65535.")
    if args.token_file is None and args.device_store is None:
        parser.error("Configure --device-store, --token-file, or both.")
    try:
        dictation_auth = trusted_path(args.dictation_auth) if args.dictation_auth is not None else None
        asyncio.run(run(args.port, args.token_file, args.socket, args.device_store, dictation_auth))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError, sqlite3.Error) as error:
        parser.exit(1, f"Codex bridge could not start: {error}\n")

#!/usr/bin/env python3
"""Relay the restricted iPhone SSH commands to the Mac's Codex bridge."""

import asyncio
import os
import re
import socket
import sys

from websockets.asyncio.client import connect
from websockets.exceptions import InvalidStatus, WebSocketException


ROUTES = {
    "riptide-codex": "/codex",
    "riptide-codex-pair": "/codex/pair",
    "riptide-codex-dictation": "/riptide-dictation",
}
LOOPBACK = "127.0.0.1", 18768
MAX_MESSAGE = 16 * 1024 * 1024
DEVICE_SECRET = re.compile(rb"[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]\n")


async def read_line(reader, limit):
    frame = await reader.readuntil(b"\n")
    if len(frame) > limit + 1:
        raise ValueError("SSH message is too large")
    return frame


async def send_messages(reader, upstream):
    while True:
        await upstream.send((await read_line(reader, MAX_MESSAGE))[:-1].decode("utf-8"))


async def receive_messages(upstream, writer):
    async for frame in upstream:
        if not isinstance(frame, str):
            raise ValueError("The Codex bridge must return text messages")
        # Line breaks in JSON strings are escaped. Literal line breaks can only
        # be formatting between tokens and must not become SSH frame boundaries.
        writer.write(frame.replace("\n", "").encode("utf-8") + b"\n")
        await writer.drain()


async def relay(path, reader, writer):
    credential = await asyncio.wait_for(reader.readexactly(44), timeout=5)
    if not DEVICE_SECRET.fullmatch(credential):
        raise ValueError("Invalid Codex credential")
    headers = {"Authorization": "Bearer " + credential[:-1].decode("ascii")}
    loop = asyncio.get_running_loop()
    with socket.socket() as tcp:
        tcp.setblocking(False)
        await asyncio.wait_for(loop.sock_connect(tcp, LOOPBACK), timeout=5)
        try:
            # Supply the already connected socket so a redirect cannot send the
            # credential to any other destination.
            async with connect(f"ws://localhost{path}", sock=tcp, proxy=None, additional_headers=headers,
                               open_timeout=5, close_timeout=2, max_size=MAX_MESSAGE, max_queue=2,
                               compression=None) as upstream:
                send = asyncio.create_task(send_messages(reader, upstream))
                receive = asyncio.create_task(receive_messages(upstream, writer))
                try:
                    done, _ = await asyncio.wait((send, receive), return_when=asyncio.FIRST_COMPLETED)
                    for task in done:
                        task.result()
                finally:
                    send.cancel()
                    receive.cancel()
                    await asyncio.gather(send, receive, return_exceptions=True)
        except InvalidStatus as error:
            if path != "/codex/pair" or error.response.status_code not in (401, 403):
                raise
            writer.write(b'{"ok":false}\n')
            await writer.drain()


async def main(path):
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_MESSAGE)
    incoming, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    try:
        outgoing, protocol = await loop.connect_write_pipe(asyncio.streams.FlowControlMixin, sys.stdout.buffer)
        writer = asyncio.StreamWriter(outgoing, protocol, None, loop)
        try:
            await relay(path, reader, writer)
        finally:
            writer.close()
    finally:
        incoming.close()


if __name__ == "__main__":
    route = ROUTES.get(os.environ.get("SSH_ORIGINAL_COMMAND"))
    if route is None:
        sys.exit(1)
    try:
        asyncio.run(main(route))
    except asyncio.IncompleteReadError:
        pass
    except (OSError, ValueError, TimeoutError, asyncio.LimitOverrunError, WebSocketException):
        sys.exit(1)

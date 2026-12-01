import asyncio
import json
import os
import secrets
import sys
import unittest
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve


HOST = Path(__file__).parent


class CodexSSHRelayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.credential = secrets.token_urlsafe(32)
        self.requests = []
        server = await self.enterAsyncContext(serve(self.echo, "127.0.0.1", 0, process_request=self.authorize))
        self.port = server.sockets[0].getsockname()[1]

    def authorize(self, _connection, request):
        self.requests.append((request.path, request.headers.get("Authorization")))
        if request.headers.get("Authorization") != "Bearer " + self.credential:
            return _connection.respond(HTTPStatus.UNAUTHORIZED, "Pairing token required")

    async def echo(self, connection):
        frame = await connection.recv()
        await connection.send(json.dumps(json.loads(frame), indent=2))

    async def start(self, command, use_test_port=True):
        if use_test_port:
            code = (
                "import asyncio, os, codex_ssh_relay as relay; "
                f"relay.LOOPBACK = ('127.0.0.1', {self.port}); "
                "asyncio.run(relay.main(relay.ROUTES[os.environ['SSH_ORIGINAL_COMMAND']]))"
            )
            arguments = "-c", code
        else:
            arguments = (str(HOST / "codex_ssh_relay.py"),)
        process = await asyncio.create_subprocess_exec(
            sys.executable, *arguments, cwd=HOST, env={**os.environ, "SSH_ORIGINAL_COMMAND": command},
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        self.addAsyncCleanup(self.stop, process)
        return process

    @staticmethod
    async def stop(process):
        if process.returncode is None:
            process.kill()
            await process.communicate()

    async def test_relay_sends_one_frame_per_line_and_preserves_the_fixed_route(self):
        process = await self.start("riptide-codex")
        process.stdin.write(f'{self.credential}\n{{"id":1,"text":"line\\nbreak"}}\n'.encode())
        await process.stdin.drain()
        reply = await asyncio.wait_for(process.stdout.readline(), 5)
        self.assertEqual(json.loads(reply), {"id": 1, "text": "line\nbreak"})
        self.assertEqual(await asyncio.wait_for(process.wait(), 5), 0)
        self.assertEqual(self.requests, [("/codex", "Bearer " + self.credential)])

    async def test_pairing_unauthorized_status_becomes_a_declined_invitation(self):
        process = await self.start("riptide-codex-pair")
        process.stdin.write((secrets.token_urlsafe(32) + "\n").encode())
        await process.stdin.drain()
        self.assertEqual(await asyncio.wait_for(process.stdout.readline(), 5), b'{"ok":false}\n')
        self.assertEqual(await asyncio.wait_for(process.wait(), 5), 0)
        self.assertEqual([path for path, _ in self.requests], ["/codex/pair"])

    async def test_unrecognized_command_cannot_open_an_upstream_connection(self):
        process = await self.start("riptide-codex /another-route", use_test_port=False)
        output, _ = await asyncio.wait_for(process.communicate((self.credential + "\n").encode()), 5)
        self.assertEqual(output, b"")
        self.assertEqual(process.returncode, 1)
        self.assertEqual(self.requests, [])

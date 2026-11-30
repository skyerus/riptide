import asyncio
import tempfile
import unittest
from http import HTTPStatus
from pathlib import Path
from unittest.mock import patch

from websockets.asyncio.client import connect
from websockets.asyncio.server import unix_serve
from websockets.exceptions import ConnectionClosedError, InvalidStatus

from codex_unix_bridge import WS_OPTIONS, bridge_server, read_token


TOKEN = b"test-token-for-disposable-bridge-00001"
AUTH = {"Authorization": "Bearer " + TOKEN.decode()}


class TokenTests(unittest.TestCase):
    def test_reads_only_a_private_regular_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "token"
            path.write_bytes(TOKEN + b"\n")
            path.chmod(0o600)
            self.assertEqual(read_token(path), TOKEN)
            path.chmod(0o640)
            with self.assertRaises(ValueError):
                read_token(path)
            alias = path.with_name("alias")
            alias.symlink_to(path)
            with self.assertRaises(OSError):
                read_token(alias)
            path.chmod(0o600)
            path.parent.chmod(0o777)
            with self.assertRaises(ValueError):
                read_token(path)


class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temporary = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temporary.cleanup)
        path = Path(temporary.name) / "app.sock"
        self.socket_path = path
        self.paths = []
        self.disconnected = asyncio.Event()
        await self.enterAsyncContext(unix_serve(self.echo, path=path, process_request=self.upgrade))
        path.chmod(0o600)
        alias = Path(temporary.name) / "codex.sock"
        alias.symlink_to(path.name)
        self.enterContext(patch.dict(WS_OPTIONS, {"max_size": 256}))
        server = await self.enterAsyncContext(bridge_server(0, TOKEN, alias))
        self.port = server.sockets[0].getsockname()[1]
        self.assertEqual(server.sockets[0].getsockname()[0], "127.0.0.1")
        self.redirect = False

    def upgrade(self, connection, request):
        self.paths.append((request.path, request.headers.get("Authorization")))
        if self.redirect:
            response = connection.respond(HTTPStatus.TEMPORARY_REDIRECT, "Disallowed redirect")
            response.headers["Location"] = "/daemon/shutdown"
            return response

    async def echo(self, connection):
        try:
            async for message in connection:
                await connection.send(message if message != "big" else "x" * 257)
        except ConnectionClosedError:
            pass
        finally:
            self.disconnected.set()

    def phone(self, path="/codex", headers=AUTH, origin=None):
        return connect(f"ws://127.0.0.1:{self.port}{path}", additional_headers=headers,
                       origin=origin, proxy=None)

    async def test_rejects_wrong_route_credentials_and_browser(self):
        attempts = [
            (404, self.phone("/daemon/shutdown")),
            (404, self.phone("/codex?extra=1")),
            (401, self.phone(headers={})),
            (401, self.phone(headers={"Authorization": "Bearer wrong"})),
            (401, self.phone(headers=list(AUTH.items()) * 2)),
            (403, self.phone(origin="https://example.invalid")),
        ]
        for expected, connection in attempts:
            with self.subTest(expected=expected), self.assertRaises(InvalidStatus) as error:
                async with connection:
                    self.fail("Unexpected successful connection")
            self.assertEqual(error.exception.response.status_code, expected)
        self.assertEqual(self.paths, [])

    async def test_relays_to_root_without_forwarding_credentials_and_disconnects(self):
        async with self.phone() as phone:
            packet = '{"id":1,"method":"initialize"}'
            await phone.send(packet)
            self.assertEqual(await phone.recv(), packet)
        await asyncio.wait_for(self.disconnected.wait(), 2)
        self.assertEqual(self.paths, [("/", None)])

    async def test_upstream_redirect_never_reaches_shutdown(self):
        self.redirect = True
        async with self.phone() as phone:
            with self.assertRaises(ConnectionClosedError) as error:
                await phone.recv()
        self.assertEqual(error.exception.rcvd.code, 1011)
        self.assertEqual(self.paths, [("/", None)])

    async def test_revalidates_the_socket_for_reconnections(self):
        self.socket_path.chmod(0o660)
        async with self.phone() as phone:
            with self.assertRaises(ConnectionClosedError) as error:
                await phone.recv()
        self.assertEqual(error.exception.rcvd.code, 1011)
        self.assertEqual(self.paths, [])

        self.socket_path.chmod(0o600)
        async with self.phone() as phone:
            await phone.send('{}')
            self.assertEqual(await phone.recv(), '{}')
        self.assertEqual(self.paths, [("/", None)])

    async def test_bounds_both_directions_and_rejects_binary(self):
        for packet, code in [("x" * 257, 1009), ("big", 1009), (b"binary", 1003)]:
            with self.subTest(code=code), self.assertRaises(ConnectionClosedError) as error:
                async with self.phone() as phone:
                    await phone.send(packet)
                    await phone.recv()
            self.assertEqual(error.exception.rcvd.code, code)

import asyncio
import json
import secrets
import time
import tempfile
import unittest
from http import HTTPStatus
from pathlib import Path
from unittest.mock import patch

from websockets.asyncio.client import connect
from websockets.asyncio.server import unix_serve
from websockets.exceptions import ConnectionClosedError, InvalidStatus

from codex_device_pairing import DeviceStore, PAIR_ROUTE, QR_PREFIX
from codex_unix_bridge import WS_OPTIONS, bridge_server, read_token


TOKEN = b"test-token-for-disposable-bridge-00001"


def bearer(token):
    return {"Authorization": "Bearer " + token}


AUTH = bearer(TOKEN.decode())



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


class BridgeFixture(unittest.IsolatedAsyncioTestCase):
    device_pairing = False
    legacy_token = TOKEN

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
        self.device_store = DeviceStore(path.with_name("devices.sqlite3")) if self.device_pairing else None
        if not self.device_pairing:
            self.enterContext(patch.dict(WS_OPTIONS, {"max_size": 256}))
        server = await self.enterAsyncContext(bridge_server(0, self.legacy_token, alias, self.device_store))
        self.server = server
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

class BridgeTests(BridgeFixture):
    async def test_rejects_wrong_route_credentials_and_browser(self):
        attempts = [
            (404, self.phone("/daemon/shutdown")),
            (404, self.phone("/codex?extra=1")),
            (404, self.phone(PAIR_ROUTE)),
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



class DeviceBridgeTests(BridgeFixture):
    device_pairing = True
    legacy_token = secrets.token_urlsafe(32).encode("ascii")

    def invitation(self):
        code = self.device_store.issue("wss://mac.example.test/codex", "My Mac")
        self.assertTrue(code.startswith(QR_PREFIX))
        return json.loads(code.removeprefix(QR_PREFIX))["invitation"]

    async def redeem(self, invitation, credential, name="Test iPhone"):
        fields = {"protocol": 1, "deviceName": name, "deviceCredential": credential}
        async with self.phone(PAIR_ROUTE, bearer(invitation)) as phone:
            await phone.send(json.dumps(fields))
            return await phone.recv()

    async def rejects(self, expected, path, headers, origin=None):
        with self.assertRaises(InvalidStatus) as error:
            async with self.phone(path, headers, origin):
                self.fail("Unexpected successful connection")
        self.assertEqual(error.exception.response.status_code, expected)

    async def test_pairing_rejects_wrong_route_credential_and_origin(self):
        invitation = self.invitation()
        for path in ["/codex/pair/", "/codex/pair?extra=1", "/codex%2Fpair"]:
            await self.rejects(404, path, bearer(invitation))
        await self.rejects(403, PAIR_ROUTE, bearer(invitation), "https://example.test")
        await self.rejects(401, PAIR_ROUTE, bearer(self.legacy_token.decode()))
        await self.rejects(401, PAIR_ROUTE, {})
        await self.rejects(401, PAIR_ROUTE, bearer(secrets.token_urlsafe(32)))
        await self.rejects(401, PAIR_ROUTE, list(bearer(invitation).items()) * 2)
        await self.rejects(401, "/codex", bearer(invitation))
        self.assertEqual(self.paths, [])

    async def test_describes_malformed_redemption_generically_and_does_not_consume_invitation(self):
        invitation = self.invitation()
        credential = secrets.token_urlsafe(32)
        for packet in [
            b"binary",
            "invalid JSON",
            "null",
            json.dumps({"protocol": True, "deviceName": "iPhone", "deviceCredential": credential}),
            json.dumps({"protocol": 1, "deviceName": "iPhone", "deviceCredential": credential + "="}),
            json.dumps({"protocol": 1, "deviceName": "iPhone\n", "deviceCredential": credential}),
        ]:
            async with self.phone(PAIR_ROUTE, bearer(invitation)) as phone:
                await phone.send(packet)
                self.assertEqual(await phone.recv(), '{"ok":false}')
        self.assertEqual(await self.redeem(invitation, self.legacy_token.decode()), '{"ok":false}')
        self.assertEqual(await self.redeem(invitation, invitation), '{"ok":false}')
        self.assertEqual(await self.redeem(invitation, credential, "📱" * 80), '{"ok":true}')
        self.assertEqual(self.paths, [])

    async def test_expires_after_upgrade_without_consuming_or_connecting_upstream(self):
        invitation = self.invitation()
        credential = secrets.token_urlsafe(32)
        async with self.phone(PAIR_ROUTE, bearer(invitation)) as phone:
            with patch("codex_device_pairing.time") as clock:
                clock.time.return_value = time.time() + 900
                await phone.send(json.dumps({"protocol": 1, "deviceName": "iPhone", "deviceCredential": credential}))
                self.assertEqual(await phone.recv(), '{"ok":false}')
                await self.rejects(401, PAIR_ROUTE, bearer(invitation))
        self.assertEqual(self.device_store.list_devices(), [])
        self.assertEqual(self.paths, [])

    async def test_lost_result_can_retry_only_for_the_same_credential(self):
        invitation = self.invitation()
        credential = secrets.token_urlsafe(32)
        async with self.phone(PAIR_ROUTE, bearer(invitation)) as phone:
            await phone.send(json.dumps({"protocol": 1, "deviceName": "Original", "deviceCredential": credential}))
            await asyncio.wait_for(phone.wait_closed(), 2)
        self.assertEqual(await self.redeem(invitation, secrets.token_urlsafe(32)), '{"ok":false}')
        self.assertEqual(await self.redeem(invitation, credential, "Retry"), '{"ok":true}')
        self.assertEqual([device["name"] for device in self.device_store.list_devices()], ["Original"])
        await self.rejects(401, PAIR_ROUTE, bearer(credential))
        self.assertEqual(self.paths, [])

    async def test_device_only_credentials_survive_a_bridge_restart(self):
        credential = secrets.token_urlsafe(32)
        self.assertEqual(await self.redeem(self.invitation(), credential), '{"ok":true}')
        self.assertEqual(self.paths, [])
        self.server.close()
        await self.server.wait_closed()
        same_store = DeviceStore(self.device_store.path)
        bridge = await self.enterAsyncContext(bridge_server(0, None, self.socket_path, same_store))
        self.port = bridge.sockets[0].getsockname()[1]

        await self.rejects(401, "/codex", bearer(self.legacy_token.decode()))
        for _ in range(2):
            async with self.phone(headers=bearer(credential)) as phone:
                await phone.send('{"id":1,"method":"initialize"}')
                self.assertEqual(await phone.recv(), '{"id":1,"method":"initialize"}')
        self.assertEqual(self.paths, [("/", None), ("/", None)])

    async def test_optional_dictation_checks_the_same_device_credential(self):
        path = "/riptide-dictation"
        invitation = self.invitation()
        credential = secrets.token_urlsafe(32)
        await self.rejects(404, path, bearer(credential))
        self.assertEqual(await self.redeem(invitation, credential), '{"ok":true}')
        bridge = await self.enterAsyncContext(bridge_server(
            0, None, self.socket_path, self.device_store, self.socket_path.with_name("fixture-auth.json")
        ))
        self.port = bridge.sockets[0].getsockname()[1]
        await self.rejects(401, path, bearer(invitation))
        async with self.phone(path, bearer(credential)) as phone:
            await phone.send("{}")
            self.assertEqual(json.loads(await phone.recv()), {"error": "invalidAudio"})
        self.device_store.revoke(self.device_store.list_devices()[0]["id"])
        await self.rejects(401, path, bearer(credential))
        self.assertEqual(self.paths, [])

    async def test_local_revoke_disconnects_active_sessions_and_keeps_legacy_live(self):
        invitation = self.invitation()
        credential = secrets.token_urlsafe(32)
        self.assertEqual(await self.redeem(invitation, credential), '{"ok":true}')
        async with self.phone(headers=bearer(credential)) as phone, self.phone(
            headers=bearer(self.legacy_token.decode())
        ) as legacy:
            await phone.send("{}")
            self.assertEqual(await phone.recv(), "{}")
            separate_store = DeviceStore(self.device_store.path)
            device = separate_store.list_devices()[0]
            self.assertTrue(separate_store.revoke(device["id"]))
            with self.assertRaises(ConnectionClosedError) as error:
                await asyncio.wait_for(phone.recv(), 2)
            self.assertEqual(error.exception.rcvd.code, 1008)
            await legacy.send("{}")
            self.assertEqual(await legacy.recv(), "{}")
        await self.rejects(401, "/codex", bearer(credential))
        await self.rejects(401, PAIR_ROUTE, bearer(invitation))

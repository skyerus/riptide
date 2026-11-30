"""TLS loopback fixture that exercises invitation and catalog retries on iOS."""
import argparse
import asyncio
import base64
from http import HTTPStatus
import json
from pathlib import Path
import ssl

from websockets.asyncio.server import serve

from ux_codex_projects_fixture import ProjectsFixture


INVITATION = "A" * 43


class PairingFixture:
    def __init__(self, events_file):
        self.events_file = events_file
        self.projects = ProjectsFixture()
        self.credential = None
        self.catalog_failed = False

    def event(self, event):
        with self.events_file.open("a") as events:
            events.write(event + "\n")

    def authenticate(self, connection, request):
        if request.path == "/codex/pair":
            credential = INVITATION
        elif request.path == "/codex":
            credential = self.credential
        else:
            return connection.respond(HTTPStatus.NOT_FOUND, "Unknown route\n")
        if not credential or request.headers.get("Authorization") != f"Bearer {credential}":
            self.event("wrong-authentication")
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Invalid fixture credential\n")
        return None

    async def connection(self, socket):
        if socket.request.path == "/codex/pair":
            request = json.loads(await socket.recv())
            credential = request["deviceCredential"]
            decoded = base64.urlsafe_b64decode(credential + "=")
            assert request.keys() == {"protocol", "deviceName", "deviceCredential"}
            assert request["protocol"] == 1 and request["deviceName"]
            assert len(decoded) == 32 and credential != INVITATION
            assert credential == base64.urlsafe_b64encode(decoded).decode().rstrip("=")
            if self.credential is None:
                self.credential = credential
                self.event("accepted-and-disconnected")
                await socket.close()
            else:
                assert credential == self.credential
                self.event("acknowledged-same-device")
                await socket.send('{"ok":true}')
        elif not self.catalog_failed:
            self.catalog_failed = True
            self.event("catalog-disconnected")
            await socket.close()
        else:
            self.event("verified-device-connected")
            await self.projects.connection(socket)


async def run(args):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(args.cert, args.key)
    fixture = PairingFixture(args.events_file)
    async with serve(fixture.connection, "127.0.0.1", 0, ssl=tls, process_request=fixture.authenticate) as server:
        args.port_file.write_text(str(server.sockets[0].getsockname()[1]))
        await server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port-file", required=True, type=Path)
    parser.add_argument("--events-file", required=True, type=Path)
    parser.add_argument("--cert", required=True, type=Path)
    parser.add_argument("--key", required=True, type=Path)
    asyncio.run(run(parser.parse_args()))

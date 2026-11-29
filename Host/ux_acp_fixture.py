"""Loopback-only ACP v1 fixture for the universal-agent iPhone UI tests.

It deliberately implements only ACP v1 JSON-RPC.  The state lives in this
process rather than in a socket, so reconnecting a paired Riptide agent proves
that its saved session can be replayed by an ordinary ACP host.
"""

import argparse
import asyncio
import json
import ssl
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed


WORKSPACE = "/riptide-unified-agent-fixture"
MAIN_SESSION = "overlapping-main-session"
TOKEN = "fixture-" + "x" * 40


class Fixture:
    def __init__(self, omit_list: bool, history_text: str):
        self.omit_list = omit_list
        self.history = [
            self.chunk("fixture-history", history_text),
        ]

    @staticmethod
    def chunk(message_id, text):
        return {
            "sessionUpdate": "agent_message_chunk",
            "messageId": message_id,
            "content": {"type": "text", "text": text},
        }

    @staticmethod
    def error(request_id, message):
        return {"jsonrpc": "2.0", "id": request_id,
                "error": {"code": -32602, "message": message}}

    @staticmethod
    def result(request_id, result):
        return {"jsonrpc": "2.0", "id": request_id, "result": result}

    def valid_session(self, params):
        return (params.get("sessionId") == MAIN_SESSION and
                params.get("cwd") == WORKSPACE)

    async def connection(self, socket):
        list_enabled = not self.omit_list
        async def send(packet):
            await socket.send(json.dumps(packet))

        async def update(update):
            await send({"jsonrpc": "2.0", "method": "session/update",
                        "params": {"sessionId": MAIN_SESSION, "update": update}})

        try:
            async for raw in socket:
                packet = json.loads(raw)
                request_id = packet.get("id")
                method = packet.get("method")
                params = packet.get("params", {})
                if request_id is None or not isinstance(method, str) or not isinstance(params, dict):
                    continue
                if method == "initialize":
                    if params.get("protocolVersion") != 1 or params.get("clientCapabilities") != {}:
                        await send(self.error(request_id, "Expected an ACP v1 initialize request with empty clientCapabilities."))
                        continue
                    capabilities = {"loadSession": True}
                    if list_enabled:
                        capabilities["sessionCapabilities"] = {"list": {}}
                    await send(self.result(request_id, {"protocolVersion": 1,
                                                        "agentCapabilities": capabilities}))
                elif method == "session/list" and list_enabled:
                    if params:
                        await send(self.error(request_id, "session/list takes no parameters in this fixture."))
                    else:
                        await send(self.result(request_id, {"sessions": [{
                            "sessionId": MAIN_SESSION, "title": "Main Chat", "cwd": WORKSPACE,
                        }]}))
                elif method == "session/load":
                    if not self.valid_session(params) or params.get("mcpServers") != []:
                        await send(self.error(request_id, "Expected the paired ACP session ID and workspace."))
                        continue
                    for item in self.history:
                        await update(item)
                    await send(self.result(request_id, {"configOptions": []}))
                elif method == "session/prompt":
                    if params.get("sessionId") != MAIN_SESSION:
                        await send(self.error(request_id, "Expected the paired ACP session ID."))
                        continue
                    blocks = params.get("prompt")
                    if not isinstance(blocks, list) or not blocks or not all(
                            isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str)
                            for block in blocks):
                        await send(self.error(request_id, "Expected one or more standard ACP text prompt blocks."))
                        continue
                    prompt = "\n".join(block["text"] for block in blocks)
                    self.history.append({"sessionUpdate": "user_message_chunk", "messageId": "fixture-user",
                                         "content": {"type": "text", "text": prompt}})
                    for text in ("Run the smoke tests and review the release notes. ",
                                 "Then verify the rollback steps."):
                        item = self.chunk("fixture-stream-reply", text)
                        self.history.append(item)
                        await update(item)
                        await asyncio.sleep(0.12)
                    await send(self.result(request_id, {"stopReason": "end_turn"}))
                else:
                    await send({"jsonrpc": "2.0", "id": request_id,
                                "error": {"code": -32601, "message": "Not implemented by this ACP v1 fixture."}})
        except (ConnectionClosed, json.JSONDecodeError):
            pass


async def run(port_file, tls, omit_list, history_text):
    fixture = Fixture(omit_list, history_text)

    def authenticate(connection, request):
        if request.headers.get("Authorization") != f"Bearer {TOKEN}":
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Fixture credential required.\n")

    async with serve(fixture.connection, "127.0.0.1", 0, ssl=tls, process_request=authenticate) as server:
        port_file.write_text(str(server.sockets[0].getsockname()[1]), encoding="utf-8")
        await server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Loopback-only standard ACP v1 fixture for Riptide UI tests.")
    parser.add_argument("--port-file", required=True, type=Path)
    parser.add_argument("--tls-cert", required=True, type=Path)
    parser.add_argument("--tls-key", required=True, type=Path)
    parser.add_argument("--omit-session-list", action="store_true",
                        help="Advertise replay without the optional ACP session/list capability.")
    parser.add_argument("--history", default="Previously saved ACP history.",
                        help="Sanitized replay text used to distinguish independent fixture hosts.")
    args = parser.parse_args()
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.tls_cert, args.tls_key)
    asyncio.run(run(args.port_file, context, args.omit_session_list, args.history))

"""Loopback-only ACP v1 fixture for the universal-agent iPhone UI tests.

It deliberately implements only ACP v1 JSON-RPC.  The state lives in this
process rather than in a socket, so reconnecting a paired Riptide agent proves
that its saved session can be replayed by an ordinary ACP host.
"""

import argparse
import asyncio
import base64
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
    def __init__(self, omit_list: bool, history_text: str, composer_controls: bool, execution_runtime: bool = False):
        self.omit_list = omit_list
        self.composer_controls = composer_controls
        self.fast = False
        self.execution_runtime = execution_runtime
        self.runtime = "codex_app_server"
        self.model = "atlas"
        self.antigravity_model = "gemini-4-neon"
        self.antigravity_effort = "high"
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

    def config_options(self):
        model = {"id": "fixture_model", "type": "select", "category": "model", "name": "Model",
                 "currentValue": self.model, "options": [
                     {"value": "atlas", "name": "Atlas"}, {"value": "mini", "name": "Atlas Mini"},
                 ]}
        if self.execution_runtime:
            runtime = {"id": "execution_runtime", "type": "select", "category": "other", "name": "Execution runtime",
                       "currentValue": self.runtime, "options": [
                           {"value": "codex_app_server", "name": "Codex"},
                           {"value": "antigravity_acp", "name": "Google Antigravity"},
                       ]}
            if self.runtime == "antigravity_acp":
                model = {"id": "antigravity_model", "type": "select", "category": "model", "name": "Model",
                         "currentValue": self.antigravity_model, "options": [
                             {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
                             {"value": "gemini-4-carbon", "name": "Gemini 4 Carbon"},
                         ]}
                effort = {"id": "antigravity_thought_level", "type": "select", "category": "thought_level",
                          "name": "Thought level", "currentValue": self.antigravity_effort,
                          "options": [{"value": value, "name": value.capitalize()}
                                      for value in ("low", "medium", "high")]}
                return [runtime, model, effort]
            return [runtime, model]
        if not self.composer_controls:
            return []
        return [
            model,
            {"id": "fixture_fast", "type": "boolean", "category": "speed",
             "name": "Fast mode", "currentValue": self.fast},
        ]

    async def connection(self, socket):
        if socket.request.path == "/riptide-dictation":
            request = json.loads(await socket.recv())
            expected = base64.b64encode(b"fixture audio").decode()
            reply = {"text": "Check the rollback steps."} if request == {"audio": expected} else {"error": "invalidAudio"}
            await socket.send(json.dumps(reply))
            return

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
                    standard = {"session": {"configOptions": {"boolean": {}}}}
                    allowed = (standard,) if self.composer_controls else ({}, standard)
                    if params.get("protocolVersion") != 1 or params.get("clientCapabilities") not in allowed:
                        await send(self.error(request_id, "Expected ACP v1 and standard client capabilities."))
                        continue
                    capabilities = {"loadSession": True}
                    if self.composer_controls:
                        capabilities["_meta"] = {"riptide.app/dictation": 1}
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
                    fields = {"configOptions": self.config_options()}
                    if self.execution_runtime:
                        fields["models"] = {"currentModelId": "atlas", "availableModels": [
                            {"modelId": "atlas", "name": "Atlas"},
                        ]}
                    await send(self.result(request_id, fields))
                elif method == "session/set_config_option" and self.execution_runtime:
                    config_id = params.get("configId")
                    value = params.get("value")
                    if params.get("sessionId") != MAIN_SESSION:
                        await send(self.error(request_id, "Expected the paired ACP session ID."))
                        continue
                    if config_id == "execution_runtime" and value in {"codex_app_server", "antigravity_acp"}:
                        self.runtime = value
                    elif config_id == "fixture_model" and self.runtime == "codex_app_server" and value in {"atlas", "mini"}:
                        self.model = value
                    elif config_id == "antigravity_model" and self.runtime == "antigravity_acp" and value in {"gemini-4-neon", "gemini-4-carbon"}:
                        self.antigravity_model = value
                    elif config_id == "antigravity_thought_level" and self.runtime == "antigravity_acp" and value in {"low", "medium", "high"}:
                        self.antigravity_effort = value
                    else:
                        await send(self.error(request_id, "Expected a setting supported by the active runtime."))
                        continue
                    await send(self.result(request_id, {"configOptions": self.config_options()}))
                elif method == "session/set_config_option" and self.composer_controls:
                    if (params.get("sessionId") != MAIN_SESSION or params.get("configId") != "fixture_fast"
                            or params.get("type") != "boolean" or type(params.get("value")) is not bool):
                        await send(self.error(request_id, "Expected the paired ACP boolean speed option."))
                        continue
                    self.fast = params["value"]
                    await send(self.result(request_id, {"configOptions": self.config_options()}))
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


async def run(port_file, tls, omit_list, history_text, composer_controls, execution_runtime):
    fixture = Fixture(omit_list, history_text, composer_controls, execution_runtime)

    def authenticate(connection, request):
        if request.headers.get("Authorization") != f"Bearer {TOKEN}":
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Fixture credential required.\n")
        if request.path == "/riptide-dictation" and not composer_controls:
            return connection.respond(HTTPStatus.NOT_FOUND, "Fixture dictation is disabled.\n")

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
    parser.add_argument("--composer-controls", action="store_true", help="Advertise boolean speed and the dictation relay.")
    parser.add_argument("--execution-runtime", action="store_true", help="Advertise both execution runtimes on the same saved chat.")
    args = parser.parse_args()
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.tls_cert, args.tls_key)
    asyncio.run(run(args.port_file, context, args.omit_session_list, args.history, args.composer_controls, args.execution_runtime))

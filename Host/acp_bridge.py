import argparse
import asyncio
import hmac
import json
import os
import re
import stat
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from agent_profile import PROFILE_UPDATE, connector as profile_connector, publish_changes, validate_state
from agent_usage import USAGE_READ, UsageConfig, read_usage, validate_config as validate_usage_config
from purchase_approval import (
    PURCHASE_DECIDE, PURCHASE_READ, decide_purchase, default_config as default_purchase_config, read_purchase,
)
from signet_oauth import (
    SIGNET_OAUTH_COMPLETE, SIGNET_OAUTH_START, SIGNET_OAUTH_STATUS, SIGNET_REDIRECT_URI,
    complete_signet_oauth, read_signet_status, start_signet_oauth,
)
from ssh_acp import STAGE_ATTACHMENTS, advertise_host_capabilities, rpc_id, stage_attachments

MAX_FRAME = 2 * 1024 * 1024
DICTATION_PATH = "/riptide-dictation"


def read_token(path):
    with Path(path).open(encoding="ascii") as file:
        if stat.S_IMODE(os.fstat(file.fileno()).st_mode) != 0o600:
            raise ValueError("The host token file must be mode 0600.")
        token = file.read(4097).strip()
    if not re.fullmatch(r"[a-zA-Z0-9_.~+/=\-]{32,4096}", token):
        raise ValueError("Expected a strong bearer token.")
    return token


def rpc_packet(text):
    packet = json.loads(text)
    if not isinstance(packet, dict) or packet.get("jsonrpc") != "2.0":
        raise ValueError("Expected one ACP JSON-RPC object per frame.")
    return packet


def bridge_server(port, token, command, dictation_auth=None, profile_state=None, profile_workspace=None,
                  usage_config=None, purchase_config=None):
    active = set()
    connector = profile_connector(profile_state, profile_workspace) if profile_state is not None else None
    if purchase_config is None:
        purchase_config = default_purchase_config()

    def authenticate(connection, request):
        if not ((request.path == "/acp" and command) or (request.path == DICTATION_PATH and dictation_auth)):
            return connection.respond(HTTPStatus.NOT_FOUND, "Not found\n")
        values = request.headers.get_all("Authorization")
        if len(values) != 1 or not hmac.compare_digest(values[0].encode(), f"Bearer {token}".encode()):
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Pairing token required\n")
        if len(active) >= 4:
            return connection.respond(HTTPStatus.SERVICE_UNAVAILABLE, "ACP bridge is busy\n")
        return None

    async def relay(socket):
        if len(active) >= 4:
            await socket.close(1013, "ACP bridge is busy")
            return
        active.add(socket)
        process = None
        pumps = []
        try:
            if socket.request.path == DICTATION_PATH:
                from codex_dictation import reply as dictation_reply

                frame = await asyncio.wait_for(socket.recv(), timeout=12)
                result = await dictation_reply(frame, dictation_auth) if isinstance(frame, str) else {"error": "invalidAudio"}
                await socket.send(json.dumps(result))
                return

            process = await asyncio.create_subprocess_exec(
                *command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                limit=MAX_FRAME,
            )

            initialize_id = None
            initialized = asyncio.Event()

            async def send_profile(packet):
                await socket.send(json.dumps(packet))

            async def to_agent():
                nonlocal initialize_id
                async for message in socket:
                    if not isinstance(message, str):
                        raise ValueError("Expected a text frame.")
                    packet = rpc_packet(message)
                    method = packet.get("method")
                    if method == STAGE_ATTACHMENTS and initialized.is_set():
                        await socket.send(json.dumps(stage_attachments(packet)))
                        continue
                    if (method == USAGE_READ and usage_config is not None and usage_config.enabled
                            and initialized.is_set() and rpc_id(packet.get("id"))):
                        params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                        runtime = params.get("runtime") if isinstance(params.get("runtime"), str) else None
                        result = await read_usage(usage_config, runtime=runtime)
                        await socket.send(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result},
                                                     ensure_ascii=False, separators=(",", ":")))
                        continue
                    if (method == PURCHASE_READ and purchase_config is not None and purchase_config.enabled
                            and initialized.is_set() and rpc_id(packet.get("id"))):
                        params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                        result = await read_purchase(purchase_config, params.get("mandateId", ""))
                        await socket.send(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result},
                                                     ensure_ascii=False, separators=(",", ":")))
                        continue
                    if (method == PURCHASE_DECIDE and purchase_config is not None and purchase_config.enabled
                            and initialized.is_set() and rpc_id(packet.get("id"))):
                        params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                        result = await decide_purchase(
                            purchase_config,
                            mandate_id=params.get("mandateId", ""),
                            decision=params.get("decision", ""),
                            mandate_sha256=params.get("mandateSha256", ""),
                            signature_b64=params.get("signatureBase64", ""),
                            public_key_b64=params.get("publicKeyBase64", ""),
                            device_id=params.get("deviceId", ""),
                            auth_method=params.get("authMethod", "face_id_secure_enclave"),
                            note=params.get("note", ""),
                        )
                        await socket.send(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result},
                                                     ensure_ascii=False, separators=(",", ":")))
                        continue
                    if (method == SIGNET_OAUTH_STATUS and purchase_config is not None and purchase_config.enabled
                            and initialized.is_set() and rpc_id(packet.get("id"))):
                        result = await read_signet_status(purchase_config)
                        await socket.send(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result},
                                                     ensure_ascii=False, separators=(",", ":")))
                        continue
                    if (method == SIGNET_OAUTH_START and purchase_config is not None and purchase_config.enabled
                            and initialized.is_set() and rpc_id(packet.get("id"))):
                        params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                        result = await start_signet_oauth(
                            purchase_config,
                            integration_id=params.get("integrationId", ""),
                            instance_id=params.get("instanceId", "personal"),
                            label=params.get("label", ""),
                            scopes=params.get("scopes"),
                            redirect_uri=params.get("redirectUri", SIGNET_REDIRECT_URI),
                            grant_agent_id=params.get("grantAgentId", "*"),
                        )
                        await socket.send(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result},
                                                     ensure_ascii=False, separators=(",", ":")))
                        continue
                    if (method == SIGNET_OAUTH_COMPLETE and purchase_config is not None and purchase_config.enabled
                            and initialized.is_set() and rpc_id(packet.get("id"))):
                        params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                        result = await complete_signet_oauth(
                            purchase_config,
                            state=params.get("state", ""),
                            code=params.get("code", ""),
                            grant_agent_id=params.get("grantAgentId", "*"),
                        )
                        await socket.send(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result},
                                                     ensure_ascii=False, separators=(",", ":")))
                        continue
                    if method == "initialize" and rpc_id(packet.get("id")):
                        initialize_id = packet["id"]
                    if connector and method in ("session/new", "session/load"):
                        params = packet.get("params")
                        if isinstance(params, dict) and params.get("mcpServers") == []:
                            params["mcpServers"] = [connector]
                    process.stdin.write((json.dumps(packet, ensure_ascii=False, separators=(",", ":")) + "\n").encode())
                    await process.stdin.drain()

            async def to_phone():
                while line := await process.stdout.readline():
                    packet = rpc_packet(line.decode())
                    if packet.get("method") == PROFILE_UPDATE:
                        continue
                    if rpc_id(packet.get("id")) and packet["id"] == initialize_id and "method" not in packet:
                        if advertise_host_capabilities(packet, dictation_enabled=bool(dictation_auth),
                                                       usage_enabled=bool(usage_config and usage_config.enabled),
                                                       purchase_enabled=bool(purchase_config and purchase_config.enabled),
                                                       signet_oauth_enabled=bool(purchase_config and purchase_config.enabled)):
                            initialized.set()
                    await socket.send(json.dumps(packet, ensure_ascii=False, separators=(",", ":")))

            pumps = [asyncio.create_task(to_agent()), asyncio.create_task(to_phone())]
            if connector:
                pumps.append(asyncio.create_task(publish_changes(profile_state, initialized, send_profile)))
            done, _ = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        except ConnectionClosed:
            pass
        except (OSError, ValueError, TimeoutError):
            reason = "Dictation transport closed" if socket.request.path == DICTATION_PATH else "ACP transport closed"
            await socket.close(1011, reason)
        finally:
            for task in pumps:
                task.cancel()
            await asyncio.gather(*pumps, return_exceptions=True)
            if process is not None:
                process.stdin.close()
                if process.returncode is None:
                    try:
                        process.terminate()
                        await asyncio.wait_for(process.wait(), timeout=3)
                    except TimeoutError:
                        process.kill()
                        await process.wait()
                    except ProcessLookupError:
                        pass
            active.discard(socket)

    return serve(
        relay, "127.0.0.1", port, process_request=authenticate, origins=[None],
        max_size=MAX_FRAME, open_timeout=8, close_timeout=3,
    )


async def run(args):
    usage_config = UsageConfig(
        provider=args.usage_provider,
        source_url=args.usage_source,
        token_file=args.usage_token_file,
        account_id=args.usage_account,
        command=args.usage_command,
        provider_name=args.usage_name,
        codex_auth_file=args.codex_dictation_auth,
    )
    async with bridge_server(args.port, read_token(args.token_file), args.command, args.codex_dictation_auth,
                             args.agent_profile_state, args.agent_profile_workspace,
                             usage_config=usage_config if usage_config.enabled else None) as bridge:
        name = "ACP bridge" if args.command else "Dictation relay"
        print(f"{name} on 127.0.0.1:{bridge.sockets[0].getsockname()[1]}", flush=True)
        await bridge.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Carry stdio ACP over a host-owned private TLS proxy.")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--token-file", required=True)
    parser.add_argument("--codex-dictation-auth", metavar="CODEX_AUTH_FILE")
    parser.add_argument("--agent-profile-state", type=Path)
    parser.add_argument("--agent-profile-workspace", type=Path,
                        help="Absolute trusted workspace for images used by the agent profile tools.")
    parser.add_argument("--usage-provider", choices=("antigravity", "codex", "http"))
    parser.add_argument("--usage-source")
    parser.add_argument("--usage-token-file", type=Path)
    parser.add_argument("--usage-account")
    parser.add_argument("--usage-command")
    parser.add_argument("--usage-name")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command[:1] == ["--"]:
        args.command.pop(0)
    if args.codex_dictation_auth and not os.path.isabs(args.codex_dictation_auth):
        parser.error("An absolute Codex auth file path is required.")
    if not (args.command or args.codex_dictation_auth):
        parser.error("Provide a fixed ACP command after -- or enable Codex dictation.")
    if args.agent_profile_state:
        try:
            validate_state(args.agent_profile_state)
        except (OSError, ValueError) as error:
            parser.error(str(error))
    if args.agent_profile_workspace and (not args.agent_profile_state or not args.agent_profile_workspace.is_absolute()):
        parser.error("An absolute agent profile workspace requires --agent-profile-state.")
    usage_config = UsageConfig(
        provider=args.usage_provider,
        source_url=args.usage_source,
        token_file=args.usage_token_file,
        account_id=args.usage_account,
        command=args.usage_command,
        provider_name=args.usage_name,
        codex_auth_file=args.codex_dictation_auth,
    )
    if usage_config.enabled:
        try:
            validate_usage_config(usage_config)
        except (OSError, ValueError) as error:
            parser.error(str(error))
    try:
        asyncio.run(run(args))
    except KeyboardInterrupt:
        pass

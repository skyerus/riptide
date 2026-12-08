"""Authorize a device-generated key for one operator-configured Hermes profile."""

import argparse
import asyncio
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

from agent_profile import validate_state
from hermes_chrome_profile import ChromePolicy, PROFILE, absolute_path
from hermes_ssh_talk import shared_gateway_for
from ssh_acp import validate_sender
from ssh_pairing_files import Edit, key_identity, lock_keys, read_owned, require
MAX_REQUEST = 4096


async def verify_chat(command, workspace, chat_id):
    """Use the same ACP catalog and load capability the iPhone checks."""
    agent = await asyncio.create_subprocess_exec(
        *command, cwd=workspace, stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        limit=2 * 1024 * 1024,
    )

    async def call(request_id, method, params):
        request = {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}
        agent.stdin.write(json.dumps(request).encode() + b"\n")
        await agent.stdin.drain()
        while line := await agent.stdout.readline():
            frame = json.loads(line)
            if frame.get("id") == request_id:
                result = frame.get("result")
                if isinstance(result, dict):
                    return result
                break
        raise ValueError("Hermes did not confirm the main chat.")

    try:
        async with asyncio.timeout(10):
            initialized = await call(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            capabilities = initialized.get("agentCapabilities", {})
            require(capabilities.get("loadSession") is True, "Hermes does not support loading this chat.")
            cursor = None
            seen = set()
            while True:
                listed = await call(2 + len(seen), "session/list", {"cursor": cursor} if cursor else {})
                if any(row.get("sessionId") == chat_id and row.get("cwd") == workspace
                       for row in listed.get("sessions", [])):
                    return
                cursor = listed.get("nextCursor")
                if not isinstance(cursor, str) or cursor in seen:
                    raise ValueError("The main chat is not listed by Hermes ACP in the configured workspace.")
                seen.add(cursor)
    finally:
        if agent.returncode is None:
            try:
                agent.kill()
            except ProcessLookupError:
                pass
        await agent.wait()


def register_key(path, public_key, command, profile):
    quoted = shlex.join(command).replace('"', r'\"')
    require(not any(c in quoted for c in "\r\n"), "Invalid on-host pairing configuration.")
    key = " ".join(public_key)
    entry = f'restrict,command="{quoted}" {key} riptide-{profile}'
    with lock_keys(path):
        content, mode = read_owned(path)
        require(content is not None, "The SSH authorized keys file does not exist.")
        source = content.decode()
        match = re.compile(rf"(?:^|\s){re.escape(key)}(?:\s|$)")
        matches = [line for line in source.splitlines() if not line.lstrip().startswith("#") and match.search(line)]
        if matches:
            require(matches == [entry], "This device key is already authorized for a different route.")
            return
        separator = "" if not source or source.endswith("\n") else "\n"
        Edit(path, content, (source + separator + entry + "\n").encode(), mode).apply()


def pair(config_path, wrapper, request, *, codex_dictation_auth=None, attention_socket=None, hermes_talk_config=None,
         sender=None, agent_profile_state_dir=None, enable_ui_cards=False):
    require(isinstance(request, dict) and set(request) == {"profile", "publicKey"}, "Invalid pairing request.")
    profile = request["profile"]
    raw_key = request["publicKey"]
    require(isinstance(profile, str) and PROFILE.fullmatch(profile), "Invalid Hermes profile.")
    require(isinstance(raw_key, str) and re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/=]{50,100}", raw_key),
            "Invalid device public key.")
    config, _ = read_owned(absolute_path(str(config_path)))
    require(config is not None, "Hermes pairing is not configured on this host.")
    config = json.loads(config)
    target = config["targets"].get(profile)
    require(isinstance(target, dict), "This Hermes profile is not enabled for pairing.")
    name, chat_id = target["name"], target["mainSessionID"]
    workspace = absolute_path(target["workspace"])
    require(isinstance(name, str) and 0 < len(name) <= 80
            and isinstance(chat_id, str) and 0 < len(chat_id) <= 256 and workspace.is_dir(),
            "Invalid on-host pairing configuration.")
    resolved_sender = validate_sender(
        sender if sender is not None else target.get("sender", config.get("sender"))
    )
    hermes = absolute_path(config["hermes"])
    keys = absolute_path(config["authorizedKeys"])
    options = []
    if resolved_sender is not None:
        options.extend(["--sender", resolved_sender])
    if codex_dictation_auth is not None:
        auth = absolute_path(codex_dictation_auth)
        options.extend(["--codex-dictation-auth", str(auth)])
    raw_profile_dir = (
        agent_profile_state_dir
        if agent_profile_state_dir is not None
        else config.get("agentProfileStateDir")
    )
    if raw_profile_dir is not None:
        profile_dir = absolute_path(str(raw_profile_dir))
        profile_state = profile_dir / f"{profile}.json"
        validate_state(profile_state)
        options.extend(["--agent-profile-state", str(profile_state)])
    if attention_socket is not None:
        options.extend(["--attention-socket", str(attention_socket), "--attention-profile", profile])
    command = [str(hermes), "-p", profile, "acp"]
    key = key_identity(raw_key)
    asyncio.run(verify_chat(command, str(workspace), chat_id))
    if "chrome" in config:
        policy = ChromePolicy.from_config(config["chrome"])
        home = policy.profile_home(profile)
        provisioning = subprocess.run(
            [str(policy.python), "-B", str(wrapper.with_name("hermes_chrome_profile.py")), str(home),
             str(wrapper.parent / "hermes-browser-handoff" / "SKILL.md")],
            capture_output=True, timeout=10,
        )
        require(provisioning.returncode == 0, "The host could not prepare this profile's Chrome browser.")
        options.extend(policy.options(home, hermes))
    if shared_gateway_for(hermes_talk_config, hermes):
        options.extend(["--hermes-talk-config", str(hermes_talk_config)])
    if enable_ui_cards or config.get("enableUiCards") is True:
        options.append("--enable-ui-cards")
    register_key(keys, key, [sys.executable, str(wrapper), "--workspace", str(workspace), *options, "--", *command],
                 profile)
    reply = {"name": name, "workspace": str(workspace), "mainSessionID": chat_id}
    if resolved_sender is not None:
        reply["sender"] = resolved_sender
    return reply


def serve(config_path, wrapper, *, codex_dictation_auth=None, attention_socket=None, hermes_talk_config=None,
          sender=None, agent_profile_state_dir=None, enable_ui_cards=False):
    try:
        frame = sys.stdin.buffer.readline(MAX_REQUEST + 1)
        require(len(frame) <= MAX_REQUEST and frame.endswith(b"\n"), "Invalid pairing request.")
        reply = pair(config_path, wrapper, json.loads(frame), codex_dictation_auth=codex_dictation_auth,
                     attention_socket=attention_socket, hermes_talk_config=hermes_talk_config, sender=sender,
                     agent_profile_state_dir=agent_profile_state_dir, enable_ui_cards=enable_ui_cards)
    except ValueError as error:
        reply = {"error": str(error)}
    except (KeyError, TypeError, AttributeError, OSError, subprocess.TimeoutExpired):
        reply = {"error": "The host could not complete this Hermes pairing."}
    print(json.dumps(reply), flush=True)
    return int("error" in reply)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True, help="Absolute Hermes pairing manifest path.")
    parser.add_argument("--wrapper", type=Path, default=Path(__file__).resolve().with_name("ssh_acp.py"),
                        help="Absolute versioned ssh_acp.py wrapper path.")
    parser.add_argument("--profile", required=True, help="Configured Hermes profile ID to authorize.")
    parser.add_argument("--public-key", required=True, help="Device ssh-ed25519 public key.")
    parser.add_argument("--sender", help="Authenticated human sender name bound to this device key.")
    parser.add_argument("--codex-dictation-auth", type=Path)
    parser.add_argument("--attention-socket", type=Path)
    parser.add_argument("--hermes-talk-config", type=Path)
    parser.add_argument("--agent-profile-state-dir", type=Path,
                        help="Owner-only directory for per-profile Riptide agent profile state files.")
    parser.add_argument("--enable-ui-cards", action="store_true",
                        help="Enable the Riptide interactive action-card MCP tool for the paired route.")
    args = parser.parse_args(argv)
    try:
        wrapper = absolute_path(str(args.wrapper))
        require(wrapper.name == "ssh_acp.py" and wrapper.is_file(),
                "Use an existing absolute ssh_acp.py wrapper path.")
        reply = pair(
            args.config,
            wrapper,
            {"profile": args.profile, "publicKey": args.public_key.strip()},
            codex_dictation_auth=str(args.codex_dictation_auth) if args.codex_dictation_auth else None,
            attention_socket=args.attention_socket,
            hermes_talk_config=args.hermes_talk_config,
            sender=args.sender,
            agent_profile_state_dir=args.agent_profile_state_dir,
            enable_ui_cards=args.enable_ui_cards,
        )
    except ValueError as error:
        parser.exit(1, f"Hermes pairing enrollment failed. {error}\n")
    except (KeyError, TypeError, AttributeError, OSError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"Hermes pairing enrollment failed ({type(error).__name__}).\n")
    print(json.dumps(reply))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

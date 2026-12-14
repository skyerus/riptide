#!/usr/bin/env python3
"""Install or update the versioned Riptide persistent ACP daemon on a VPS."""

import argparse
import asyncio
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time
from urllib.parse import urlparse

DEPLOY = Path(__file__).resolve().parent
UNIT_TEMPLATE = DEPLOY / "riptide-acp-daemon.service"
DEFAULT_AUTHORIZED_KEYS = Path("/root/.ssh/authorized_keys")
DEFAULT_PAIRING_MANIFEST = Path("/root/.hermes/riptide-pairing-manifest.json")
DEFAULT_CONFIG = Path("/etc/riptide/acp-daemon.json")
DEFAULT_ENV = Path("/etc/riptide/acp-daemon.env")
DEFAULT_UNIT_TARGET = Path("/etc/systemd/system/riptide-acp-daemon.service")
DEFAULT_SOCKET = Path("/run/riptide-acp/daemon.sock")
DEFAULT_WS_LISTEN_PORT = 8789
CADDY_BLOCK_BEGIN = "# BEGIN RIPTIDE WSS MUX"
CADDY_BLOCK_END = "# END RIPTIDE WSS MUX"

_COMMAND_OPTION = re.compile(r'command="((?:[^"\\]|\\.)*)"')


def extract_profiles_from_authorized_keys(text):
    """Extract unique `(workspace, command)` profiles from restricted `ssh_acp.py` keys."""
    profiles = []
    seen = set()
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = _COMMAND_OPTION.search(line)
        if not match:
            continue
        raw_command = match.group(1).replace(r'\"', '"').replace(r"\\", "\\")
        try:
            argv = shlex.split(raw_command)
        except ValueError:
            continue
        if not any(Path(token).name == "ssh_acp.py" for token in argv):
            continue
        if "--" not in argv or "--workspace" not in argv:
            continue
        sep = argv.index("--")
        prefix = argv[:sep]
        agent_command = argv[sep + 1:]
        if not agent_command or not os.path.isabs(agent_command[0]):
            continue
        ws_index = prefix.index("--workspace")
        if ws_index + 1 >= len(prefix):
            continue
        workspace = prefix[ws_index + 1]
        if not os.path.isabs(workspace):
            continue
        key = (workspace, tuple(agent_command))
        if key not in seen:
            seen.add(key)
            profiles.append({"workspace": workspace, "command": list(agent_command)})
    return profiles


def _load_manifest_primary_sessions(manifest_paths):
    """Map normalized workspace paths to pinned `mainSessionID` values from pairing manifests."""
    sessions = {}
    seen_paths = set()
    for raw_path in manifest_paths:
        if not raw_path:
            continue
        path = Path(raw_path)
        key = str(path)
        if key in seen_paths or not path.is_file():
            continue
        seen_paths.add(key)
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        targets = data.get("targets") if isinstance(data, dict) else None
        if not isinstance(targets, dict):
            continue
        for target in targets.values():
            if not isinstance(target, dict):
                continue
            workspace = target.get("workspace")
            sid = target.get("mainSessionID") or target.get("mainSessionId")
            if isinstance(workspace, str) and os.path.isabs(workspace) and isinstance(sid, str) and sid:
                sessions[workspace] = sid
                sessions[os.path.realpath(workspace)] = sid
    return sessions


def extract_profile_configs_from_authorized_keys(text, *, host_dir=None, pairing_manifest=None):
    """Extract allowlisted profiles plus deterministic prewarm metadata from `authorized_keys`."""
    base_dir = Path(host_dir).resolve() if host_dir is not None else DEPLOY.parent
    if str(base_dir) not in sys.path:
        sys.path.insert(0, str(base_dir))
    import ssh_acp

    parser = ssh_acp.build_parser()
    profiles = []
    by_key = {}
    manifest_paths = []
    if pairing_manifest is not None:
        manifest_paths.append(pairing_manifest)
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = _COMMAND_OPTION.search(line)
        if not match:
            continue
        raw_command = match.group(1).replace(r'\"', '"').replace(r"\\", "\\")
        try:
            argv = shlex.split(raw_command)
        except ValueError:
            continue
        script_idx = next((idx for idx, token in enumerate(argv) if Path(token).name == "ssh_acp.py"), None)
        if script_idx is None or "--" not in argv[script_idx + 1:]:
            continue
        cli_tail = argv[script_idx + 1:]
        sep = cli_tail.index("--")
        prefix = cli_tail[:sep]
        agent_command = cli_tail[sep + 1:]
        if "--notification-device" in prefix or "--workspace" not in prefix:
            continue
        if not agent_command or not os.path.isabs(agent_command[0]):
            continue
        ws_index = prefix.index("--workspace")
        if ws_index + 1 >= len(prefix):
            continue
        workspace = prefix[ws_index + 1]
        if not os.path.isabs(workspace):
            continue
        key = (workspace, tuple(agent_command))
        entry = {"workspace": workspace, "command": list(agent_command)}
        try:
            parsed = parser.parse_args(list(cli_tail))
            if parsed.pairing_config is not None:
                manifest_paths.append(parsed.pairing_config)
            py_exe = argv[0] if script_idx > 0 and os.path.isabs(argv[0]) else sys.executable
            browser_mcp = None
            if parsed.hermes_browser_mcp and parsed.hermes_screen:
                python_path, source_path = map(Path, parsed.hermes_browser_mcp)
                home_path = Path(parsed.hermes_screen[0])
                if (python_path.is_absolute() and source_path.is_absolute()
                        and source_path.is_dir() and home_path.is_absolute() and home_path.is_dir()):
                    from hermes_browser_mcp import connector as browser_connector
                    browser_mcp = browser_connector(python_path, source_path, home_path.resolve())
            connectors = ssh_acp.build_connectors(
                browser_mcp=browser_mcp,
                pairing_config=parsed.pairing_config,
                profile_state=parsed.agent_profile_state,
                workspace=workspace,
                ui_cards=parsed.enable_ui_cards,
                python_executable=py_exe,
                host_dir=base_dir,
            )
            entry["prewarmMcpServers"] = connectors
            if parsed.hermes_talk_config is not None:
                entry["hermesTalkConfig"] = str(parsed.hermes_talk_config)
            if parsed.hermes_screen is not None:
                entry["hermesScreenHome"] = str(parsed.hermes_screen[0])
        except (SystemExit, ValueError, OSError):
            pass
        if key not in by_key:
            by_key[key] = len(profiles)
            profiles.append(entry)
        else:
            existing_idx = by_key[key]
            existing = profiles[existing_idx]
            existing_mcps = existing.get("prewarmMcpServers") or []
            new_mcps = entry.get("prewarmMcpServers") or []
            # When multiple authorized keys target the same profile, prefer the key with the
            # richest MCP server set (breaking ties toward the newer/later entry) so daemon
            # prewarm matches the active device instead of flipping Editor MCP tools back and forth.
            if len(new_mcps) >= len(existing_mcps):
                profiles[existing_idx] = entry
    primary_sessions = _load_manifest_primary_sessions(manifest_paths)
    for entry in profiles:
        ws = entry["workspace"]
        sid = primary_sessions.get(ws) or primary_sessions.get(os.path.realpath(ws))
        if sid:
            entry["primarySessionId"] = sid
    return profiles


def _write_mode_0600(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


async def _health_check(socket_path):
    reader, writer = await asyncio.wait_for(asyncio.open_unix_connection(str(socket_path)), timeout=2.0)
    try:
        writer.write(b'{"operation":"health"}\n')
        await writer.drain()
        line = await asyncio.wait_for(reader.readline(), timeout=2.0)
        return json.loads(line) if line else None
    finally:
        writer.close()
        await writer.wait_closed()


def wait_for_health(socket_path, timeout=10.0):
    deadline = time.monotonic() + timeout
    last_error = None
    while time.monotonic() < deadline:
        try:
            reply = asyncio.run(_health_check(socket_path))
            if isinstance(reply, dict) and reply.get("ok") is True:
                return reply
        except Exception as exc:
            last_error = exc
        time.sleep(0.2)
    raise RuntimeError(f"riptide-acp-daemon did not become healthy at {socket_path}: {last_error}")


def _validate_ws_mux_url(url):
    parsed = urlparse(url.strip())
    if (parsed.scheme != "wss" or not parsed.hostname
            or parsed.username is not None or parsed.password is not None
            or parsed.fragment):
        raise ValueError(f"Invalid WSS mux URL (expected wss://<host>/mux): {url}")
    path = parsed.path or "/mux"
    if path != "/mux":
        raise ValueError(f"WSS mux URL path must be /mux: {url}")
    port = f":{parsed.port}" if parsed.port else ""
    return f"wss://{parsed.hostname}{port}/mux", parsed.hostname


def render_caddy_ws_block(hostname, listen_port):
    return "\n".join([
        CADDY_BLOCK_BEGIN,
        f"{hostname} {{",
        "\theader {",
        '\t\tStrict-Transport-Security "max-age=31536000; includeSubDomains"',
        '\t\tX-Content-Type-Options "nosniff"',
        "\t\t-Server",
        "\t}",
        "\thandle /mux {",
        f"\t\treverse_proxy 127.0.0.1:{listen_port} {{",
        "\t\t\tflush_interval -1",
        "\t\t}",
        "\t}",
        "\thandle /signet/oauth/callback {",
        "\t\tredir riptide://signet/oauth/callback?{query} 302",
        "\t}",
        "\thandle {",
        "\t\trespond 404",
        "\t}",
        "}",
        CADDY_BLOCK_END,
    ])


def upsert_caddyfile_ws_block(caddyfile_path, hostname, listen_port):
    existing = caddyfile_path.read_text(encoding="utf-8") if caddyfile_path.exists() else ""
    block = render_caddy_ws_block(hostname, listen_port)
    pattern = re.compile(
        rf"{re.escape(CADDY_BLOCK_BEGIN)}.*?{re.escape(CADDY_BLOCK_END)}",
        re.DOTALL,
    )
    if pattern.search(existing):
        updated = pattern.sub(block, existing, count=1)
    else:
        sep = "\n\n" if existing.strip() else ""
        updated = existing.rstrip() + sep + block + "\n"
    tmp = caddyfile_path.with_name(f".{caddyfile_path.name}.tmp.{os.getpid()}")
    tmp.write_text(updated, encoding="utf-8")
    try:
        subprocess.run(["caddy", "validate", "--config", str(tmp), "--adapter", "caddyfile"], check=True)
        os.replace(tmp, caddyfile_path)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


def _read_existing_ws_config(config_path):
    if not config_path.is_file():
        return None, None
    try:
        raw = json.loads(config_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None, None
    if not isinstance(raw, dict):
        return None, None
    url = raw.get("wsMuxUrl") if isinstance(raw.get("wsMuxUrl"), str) else None
    port = raw.get("wsListenPort") if type(raw.get("wsListenPort")) is int else None
    return url, port


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-dir", type=Path, required=True,
                        help="Versioned Riptide release directory containing Host/riptide_acp_daemon.py")
    parser.add_argument("--authorized-keys", type=Path, default=DEFAULT_AUTHORIZED_KEYS)
    parser.add_argument("--pairing-manifest", type=Path, default=DEFAULT_PAIRING_MANIFEST)
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--env-file", type=Path, default=DEFAULT_ENV)
    parser.add_argument("--unit-target", type=Path, default=DEFAULT_UNIT_TARGET)
    parser.add_argument("--socket", type=Path, default=DEFAULT_SOCKET)
    parser.add_argument("--ws-mux-url", type=str, default=None,
                        help="Optional wss://<host>/mux endpoint served via Caddy reverse proxy.")
    parser.add_argument("--ws-listen-port", type=int, default=None,
                        help=f"Loopback TCP port for the daemon WSS mux listener (default {DEFAULT_WS_LISTEN_PORT}).")
    parser.add_argument("--disable-ws-mux", action="store_true",
                        help="Explicitly disable the daemon WSS mux listener.")
    parser.add_argument("--caddyfile", type=Path, default=None,
                        help="Optional Caddyfile to update, validate, and reload for --ws-mux-url.")
    args = parser.parse_args()

    release_dir = args.release_dir.resolve(strict=True)
    daemon_script = release_dir / "Host" / "riptide_acp_daemon.py"
    if not daemon_script.is_file():
        parser.exit(1, f"Missing daemon script: {daemon_script}\n")
    compile(daemon_script.read_bytes(), str(daemon_script), "exec")

    profiles = extract_profile_configs_from_authorized_keys(
        args.authorized_keys.read_text(encoding="utf-8"),
        host_dir=release_dir / "Host",
        pairing_manifest=args.pairing_manifest,
    )
    if not profiles:
        parser.exit(1, f"No ssh_acp.py profiles found in {args.authorized_keys}\n")

    config_payload = {"profiles": profiles}
    existing_ws_url, existing_ws_port = _read_existing_ws_config(args.config)
    ws_url_input = None if args.disable_ws_mux else (args.ws_mux_url or existing_ws_url)
    ws_hostname = None
    ws_port = None
    if ws_url_input:
        try:
            normalized_ws_url, ws_hostname = _validate_ws_mux_url(ws_url_input)
        except ValueError as exc:
            parser.exit(1, f"{exc}\n")
        ws_port = args.ws_listen_port or existing_ws_port or DEFAULT_WS_LISTEN_PORT
        if not (1024 <= ws_port <= 65535):
            parser.exit(1, f"Invalid --ws-listen-port: {ws_port}\n")
        config_payload["wsMuxUrl"] = normalized_ws_url
        config_payload["wsListenHost"] = "127.0.0.1"
        config_payload["wsListenPort"] = ws_port
        config_payload["authorizedKeysPath"] = str(args.authorized_keys.resolve())

    _write_mode_0600(args.config, json.dumps(config_payload, indent=2) + "\n")
    _write_mode_0600(args.env_file, f"RIPTIDE_ACP_DAEMON_RELEASE={release_dir}\n")
    shutil.copyfile(UNIT_TEMPLATE, args.unit_target)
    os.chmod(args.unit_target, 0o644)

    subprocess.run(["systemctl", "daemon-reload"], check=True)
    subprocess.run(["systemctl", "enable", "riptide-acp-daemon.service"], check=True)
    subprocess.run(["systemctl", "restart", "riptide-acp-daemon.service"], check=True)

    if args.caddyfile is not None and ws_hostname is not None and ws_port is not None:
        upsert_caddyfile_ws_block(args.caddyfile, ws_hostname, ws_port)
        subprocess.run(["systemctl", "reload", "caddy"], check=True)

    health = wait_for_health(args.socket)
    print(f"riptide-acp-daemon active ({len(profiles)} allowlisted profiles, health={health})")


if __name__ == "__main__":
    main()

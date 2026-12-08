#!/usr/bin/env python3
"""Install or update the versioned Riptide <-> T3 Code agent bridge on a VPS.

1. Validates the versioned release directory containing `Host/riptide_bridge_server.py`
   and `Host/mcp_http_bridge.py`.
2. Ensures mode-0600 bearer tokens exist at `/etc/riptide/riptide-bridge.token`
   (Mac -> VPS) and `/etc/riptide/t3-bridge.token` (VPS -> Mac).
3. Installs and restarts `riptide-agent-bridge.service` on `127.0.0.1:8792` and
   verifies `/health`.
4. Registers the `t3-local` stdio MCP server in each configured Hermes profile's
   `config.yaml` (preserving existing `mcp_servers` such as `agent-signet`).
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import time
import urllib.request

import yaml

DEPLOY = Path(__file__).resolve().parent
UNIT_TEMPLATE = DEPLOY / "riptide-agent-bridge.service"
DEFAULT_ENV = Path("/etc/riptide/agent-bridge.env")
DEFAULT_UNIT_TARGET = Path("/etc/systemd/system/riptide-agent-bridge.service")
DEFAULT_RIPTIDE_TOKEN = Path("/etc/riptide/riptide-bridge.token")
DEFAULT_T3_TOKEN = Path("/etc/riptide/t3-bridge.token")
DEFAULT_HERMES_HOME = Path("/root/.hermes")
DEFAULT_PORT = 8792
DEFAULT_T3_PORT = 8791


def _write_mode(path: Path, content: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


def ensure_token(path: Path, provided_value: str | None = None) -> str:
    if provided_value is not None:
        token = provided_value.strip()
        if len(token) < 24:
            raise ValueError(f"Provided token for {path} is too short.")
        _write_mode(path, token + "\n", 0o600)
        return token
    if path.is_file():
        existing = path.read_text(encoding="utf-8").strip()
        if len(existing) >= 24:
            os.chmod(path, 0o600)
            return existing
    token = secrets.token_hex(32)
    _write_mode(path, token + "\n", 0o600)
    return token


def t3_local_mcp_entry(release_dir: Path, t3_port: int, t3_token_file: Path) -> dict:
    bridge_script = str((release_dir / "Host" / "mcp_http_bridge.py").resolve())
    return {
        "command": "/usr/bin/python3",
        "args": [
            "-B",
            bridge_script,
            "--name",
            "t3-local",
            "--url",
            f"http://127.0.0.1:{t3_port}/rpc",
            "--token-file",
            str(t3_token_file),
            "--fallback-manifest",
            "t3",
            "--offline-hint",
            "Local laptop T3 Code bridge is currently offline (Mac may be asleep or SSH tunnel disconnected).",
        ],
        "timeout": 240,
    }


def discover_hermes_configs(hermes_home: Path, include_browser: bool = False) -> list[Path]:
    configs: list[Path] = []
    root_cfg = hermes_home / "config.yaml"
    if root_cfg.is_file():
        configs.append(root_cfg)
    profiles_dir = hermes_home / "profiles"
    if profiles_dir.is_dir():
        for entry in sorted(profiles_dir.iterdir()):
            if not entry.is_dir() or entry.name.startswith("."):
                continue
            if not include_browser and entry.name == "riptide-browser":
                continue
            cfg = entry / "config.yaml"
            if cfg.is_file():
                configs.append(cfg)
    return configs


def upsert_t3_local_mcp(config_path: Path, entry: dict) -> bool:
    raw = config_path.read_text(encoding="utf-8")
    data = yaml.safe_load(raw)
    if data is None:
        data = {}
    if not isinstance(data, dict):
        raise ValueError(f"Expected YAML mapping in {config_path}")
    mcp_servers = data.get("mcp_servers")
    if mcp_servers is None:
        mcp_servers = {}
        data["mcp_servers"] = mcp_servers
    if not isinstance(mcp_servers, dict):
        raise ValueError(f"Expected mapping for mcp_servers in {config_path}")
    if mcp_servers.get("t3-local") == entry:
        return False
    mcp_servers["t3-local"] = entry
    rendered = yaml.safe_dump(data, sort_keys=False, allow_unicode=True)
    mode = config_path.stat().st_mode & 0o777
    _write_mode(config_path, rendered, mode or 0o600)
    return True


def wait_for_health(port: int, timeout: float = 10.0) -> dict:
    deadline = time.monotonic() + timeout
    url = f"http://127.0.0.1:{port}/health"
    last_error = None
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2.0) as resp:
                data = json.loads(resp.read(4096).decode("utf-8"))
                if isinstance(data, dict) and data.get("ok") is True:
                    return data
        except Exception as exc:
            last_error = exc
        time.sleep(0.2)
    raise RuntimeError(f"riptide-agent-bridge did not become healthy at {url}: {last_error}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-dir", type=Path, required=True,
                        help="Versioned Riptide release directory containing Host/riptide_bridge_server.py")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--t3-port", type=int, default=DEFAULT_T3_PORT)
    parser.add_argument("--env-file", type=Path, default=DEFAULT_ENV)
    parser.add_argument("--unit-target", type=Path, default=DEFAULT_UNIT_TARGET)
    parser.add_argument("--riptide-token-file", type=Path, default=DEFAULT_RIPTIDE_TOKEN)
    parser.add_argument("--t3-token-file", type=Path, default=DEFAULT_T3_TOKEN)
    parser.add_argument("--t3-token-from-stdin", action="store_true",
                        help="Read the Mac T3 bridge bearer token from stdin and save it to --t3-token-file")
    parser.add_argument("--hermes-home", type=Path, default=DEFAULT_HERMES_HOME)
    parser.add_argument("--include-browser-profile", action="store_true")
    parser.add_argument("--skip-systemd", action="store_true",
                        help="Update configs and tokens without calling systemctl (for tests)")
    args = parser.parse_args(argv)

    release_dir = args.release_dir.resolve(strict=True)
    for rel in ("Host/riptide_bridge_server.py", "Host/mcp_http_bridge.py"):
        script = release_dir / rel
        if not script.is_file():
            parser.exit(1, f"Missing bridge script: {script}\n")
        compile(script.read_bytes(), str(script), "exec")

    ensure_token(args.riptide_token_file)
    t3_token_in = sys.stdin.read().strip() if args.t3_token_from_stdin else None
    ensure_token(args.t3_token_file, provided_value=t3_token_in)

    env_text = (
        f"RIPTIDE_AGENT_BRIDGE_RELEASE={release_dir}\n"
        f"RIPTIDE_AGENT_BRIDGE_PORT={args.port}\n"
    )
    _write_mode(args.env_file, env_text, 0o600)

    if not args.skip_systemd:
        shutil.copyfile(UNIT_TEMPLATE, args.unit_target)
        os.chmod(args.unit_target, 0o644)
        subprocess.run(["systemctl", "daemon-reload"], check=True)
        subprocess.run(["systemctl", "enable", "riptide-agent-bridge.service"], check=True)
        subprocess.run(["systemctl", "restart", "riptide-agent-bridge.service"], check=True)
        health = wait_for_health(args.port)
    else:
        health = {"ok": True, "skipped": True}

    entry = t3_local_mcp_entry(release_dir, args.t3_port, args.t3_token_file)
    updated_configs: list[str] = []
    for cfg in discover_hermes_configs(args.hermes_home, include_browser=args.include_browser_profile):
        changed = upsert_t3_local_mcp(cfg, entry)
        updated_configs.append(f"{cfg}:{'updated' if changed else 'unchanged'}")

    print(json.dumps({
        "ok": True,
        "releaseDir": str(release_dir),
        "port": args.port,
        "t3Port": args.t3_port,
        "health": health,
        "hermesConfigs": updated_configs,
    }))
    return 0


if __name__ == "__main__":
    import sys
    raise SystemExit(main())

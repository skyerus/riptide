#!/usr/bin/env python3
"""Install or update the Mac side of the Riptide <-> T3 Code agent bridge.

1. Installs `~/Library/LaunchAgents/app.riptide.t3-bridge.plist` running
   `Host/t3_bridge_server.py` on `127.0.0.1:8791`.
2. Idempotently updates the existing unified SSH tunnel script
   (e.g. `~/.agent-signet/ops/vps-tunnel.sh`) to carry both:
     - `-R 127.0.0.1:8791:127.0.0.1:8791` (VPS -> Mac T3 Code bridge)
     - `-L 127.0.0.1:8792:127.0.0.1:8792` (Mac -> VPS Riptide bridge)
   alongside existing forwards (such as `-L 127.0.0.1:8787:127.0.0.1:8787`),
   and restarts the tunnel LaunchAgent.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import subprocess
import time
import urllib.request

DEFAULT_CONFIG_DIR = Path.home() / ".config" / "riptide"
DEFAULT_LAUNCH_AGENTS = Path.home() / "Library" / "LaunchAgents"
DEFAULT_TUNNEL_SCRIPT = Path.home() / ".agent-signet" / "ops" / "vps-tunnel.sh"
DEFAULT_TUNNEL_PLIST = DEFAULT_LAUNCH_AGENTS / "studio.sablehouse.agent-signet-tunnel.plist"
DEFAULT_T3_BIN = Path.home() / ".t3" / "bin" / "t3"
DEFAULT_T3_BASE_DIR = Path.home() / ".t3"
DEFAULT_BRIDGE_LABEL = "app.riptide.t3-bridge"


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


def ensure_token(path: Path) -> str:
    if path.is_file():
        existing = path.read_text(encoding="utf-8").strip()
        if len(existing) >= 24:
            os.chmod(path, 0o600)
            return existing
    token = secrets.token_hex(32)
    _write_mode(path, token + "\n", 0o600)
    return token


def patch_tunnel_script(script_text: str, t3_port: int, riptide_port: int) -> str:
    """Add -R (t3_port), -L (riptide_port), and self-healing SSH options idempotently."""
    reverse_flag = f"-R 127.0.0.1:{t3_port}:127.0.0.1:{t3_port}"
    local_flag = f"-L 127.0.0.1:{riptide_port}:127.0.0.1:{riptide_port}"

    lines = script_text.splitlines()
    to_add = []
    for opt_name, opt_val in (
        ("ServerAliveInterval", "15"),
        ("ServerAliveCountMax", "3"),
        ("ExitOnForwardFailure", "yes"),
    ):
        if not re.search(rf"(?i)\b{opt_name}\s*(?:=|\s)", script_text):
            to_add.append(f"  -o {opt_name}={opt_val} \\")
    if reverse_flag not in script_text:
        to_add.append(f"  {reverse_flag} \\")
    if local_flag not in script_text:
        to_add.append(f"  {local_flag} \\")
    if not to_add:
        return script_text

    # Insert right before the final `user@host` target line of the ssh exec command.
    target_idx = None
    for idx in range(len(lines) - 1, -1, -1):
        stripped = lines[idx].strip()
        if stripped and not stripped.startswith("#") and "@" in stripped and not stripped.startswith("-"):
            target_idx = idx
            break
    if target_idx is None:
        raise ValueError("Could not locate SSH target line in tunnel script.")

    updated = lines[:target_idx] + to_add + lines[target_idx:]
    return "\n".join(updated) + "\n"


def stage_mac_runtime(host_src: Path, runtime_dir: Path) -> Path:
    runtime_dir.mkdir(parents=True, exist_ok=True)
    for name in ("mcp_http_bridge.py", "t3_bridge_server.py"):
        src = host_src / name
        if not src.is_file():
            raise FileNotFoundError(f"Missing required host script: {src}")
        compile(src.read_bytes(), str(src), "exec")
        dst = runtime_dir / name
        shutil.copy2(src, dst)
        os.chmod(dst, 0o755)
    return runtime_dir


def build_launch_agent_plist(
    label: str,
    python_bin: Path,
    server_script: Path,
    token_file: Path,
    config_file: Path,
    t3_bin: Path,
    port: int,
    log_dir: Path,
    peer_id: str = "skye-laptop",
    peer_name: str = "Skye's Laptop",
    base_dir: Path | None = DEFAULT_T3_BASE_DIR,
) -> dict:
    program_args = [
        str(python_bin),
        "-B",
        str(server_script),
        "--host",
        "127.0.0.1",
        "--port",
        str(port),
        "--token-file",
        str(token_file),
        "--t3-bin",
        str(t3_bin),
        "--config",
        str(config_file),
        "--peer-id",
        peer_id,
        "--peer-name",
        peer_name,
    ]
    if base_dir is not None:
        program_args.extend(["--base-dir", str(base_dir)])
    return {
        "Label": label,
        "ProgramArguments": program_args,
        "EnvironmentVariables": {
            "HOME": str(Path.home()),
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        },
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 5,
        "StandardOutPath": str(log_dir / "t3-bridge.out.log"),
        "StandardErrorPath": str(log_dir / "t3-bridge.err.log"),
    }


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
    raise RuntimeError(f"t3-bridge did not become healthy at {url}: {last_error}")


def reload_launch_agent(plist_path: Path, label: str) -> None:
    uid = os.getuid()
    subprocess.run(["launchctl", "bootout", f"gui/{uid}/{label}"], capture_output=True)
    subprocess.run(["launchctl", "bootstrap", f"gui/{uid}", str(plist_path)], check=True)
    subprocess.run(["launchctl", "kickstart", "-k", f"gui/{uid}/{label}"], check=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host-src", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--config-dir", type=Path, default=DEFAULT_CONFIG_DIR)
    parser.add_argument("--t3-port", type=int, default=8791)
    parser.add_argument("--riptide-port", type=int, default=8792)
    parser.add_argument("--peer-id", default="skye-laptop", help="Stable workstation peer ID")
    parser.add_argument("--peer-name", default="Skye's Laptop", help="Human-readable workstation peer name")
    parser.add_argument("--t3-bin", type=Path, default=DEFAULT_T3_BIN)
    parser.add_argument("--base-dir", type=Path, default=DEFAULT_T3_BASE_DIR)
    parser.add_argument("--python-bin", type=Path, default=Path(shutil.which("python3") or "/usr/bin/python3"))
    parser.add_argument("--tunnel-script", type=Path, default=DEFAULT_TUNNEL_SCRIPT)
    parser.add_argument("--tunnel-plist", type=Path, default=DEFAULT_TUNNEL_PLIST)
    parser.add_argument("--projects-json", type=Path, help="Optional JSON file with T3 projects to save into config")
    parser.add_argument("--skip-launchctl", action="store_true")
    args = parser.parse_args(argv)

    runtime_dir = stage_mac_runtime(args.host_src, args.config_dir / "bridge")
    token_file = args.config_dir / "t3-bridge.token"
    ensure_token(token_file)

    projects_file = args.config_dir / "t3-bridge.json"
    if args.projects_json is not None and args.projects_json.is_file():
        data = json.loads(args.projects_json.read_text(encoding="utf-8"))
        _write_mode(projects_file, json.dumps(data, indent=2) + "\n", 0o600)
    elif not projects_file.is_file():
        _write_mode(projects_file, json.dumps({"projects": []}, indent=2) + "\n", 0o600)

    log_dir = args.config_dir / "logs"
    log_dir.mkdir(parents=True, exist_ok=True)
    plist_path = DEFAULT_LAUNCH_AGENTS / f"{DEFAULT_BRIDGE_LABEL}.plist"
    plist_data = build_launch_agent_plist(
        label=DEFAULT_BRIDGE_LABEL,
        python_bin=args.python_bin.resolve(),
        server_script=runtime_dir / "t3_bridge_server.py",
        token_file=token_file,
        config_file=projects_file,
        t3_bin=args.t3_bin,
        port=args.t3_port,
        log_dir=log_dir,
        peer_id=args.peer_id,
        peer_name=args.peer_name,
        base_dir=args.base_dir,
    )
    plist_path.parent.mkdir(parents=True, exist_ok=True)
    with plist_path.open("wb") as handle:
        plistlib.dump(plist_data, handle)
    os.chmod(plist_path, 0o600)

    tunnel_script = args.tunnel_script
    if not tunnel_script.is_file() and args.tunnel_plist.is_file():
        prog_args = plistlib.loads(args.tunnel_plist.read_bytes()).get("ProgramArguments")
        if isinstance(prog_args, list) and prog_args and isinstance(prog_args[0], str):
            candidate = Path(prog_args[0])
            if candidate.is_file():
                tunnel_script = candidate

    tunnel_updated = False
    if tunnel_script.is_file():
        original = tunnel_script.read_text(encoding="utf-8")
        patched = patch_tunnel_script(original, args.t3_port, args.riptide_port)
        if patched != original:
            mode = tunnel_script.stat().st_mode & 0o777
            _write_mode(tunnel_script, patched, mode or 0o755)
            tunnel_updated = True

    health = {"ok": True, "skipped": True}
    if not args.skip_launchctl:
        reload_launch_agent(plist_path, DEFAULT_BRIDGE_LABEL)
        health = wait_for_health(args.t3_port)
        if args.tunnel_plist.is_file():
            tunnel_label = plistlib.loads(args.tunnel_plist.read_bytes()).get("Label")
            if isinstance(tunnel_label, str) and tunnel_label:
                reload_launch_agent(args.tunnel_plist, tunnel_label)

    print(json.dumps({
        "ok": True,
        "runtimeDir": str(runtime_dir),
        "tokenFile": str(token_file),
        "projectsFile": str(projects_file),
        "plistPath": str(plist_path),
        "tunnelUpdated": tunnel_updated,
        "health": health,
    }))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

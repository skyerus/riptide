import asyncio
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from riptide_terminal import (
    TerminalHost,
    _HistoryBuffer,
    clamp_grid,
    resolve_scoped_cwd,
    valid_terminal_id,
)


class RiptideTerminalTests(unittest.TestCase):
    def test_valid_terminal_id_and_grid_clamping(self):
        self.assertEqual(valid_terminal_id("default"), "default")
        self.assertEqual(valid_terminal_id("terminal-2"), "terminal-2")
        self.assertIsNone(valid_terminal_id(""))
        self.assertIsNone(valid_terminal_id("../escape"))
        self.assertIsNone(valid_terminal_id("a" * 65))
        self.assertEqual(clamp_grid(0, 999), (1, 200))
        self.assertEqual(clamp_grid("100", "40"), (100, 40))

    def test_resolve_scoped_cwd_blocks_escape(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            sub = root / "nested"
            sub.mkdir()
            self.assertEqual(resolve_scoped_cwd(str(root), None), str(root))
            self.assertEqual(resolve_scoped_cwd(str(root), "nested"), str(sub))
            self.assertEqual(resolve_scoped_cwd(str(root), str(sub)), str(sub))
            self.assertEqual(resolve_scoped_cwd(str(root), "/etc"), str(root))
            self.assertEqual(resolve_scoped_cwd(str(root), "../../.."), str(root))

    def test_history_buffer_preserves_utf8_boundaries(self):
        buf = _HistoryBuffer(limit=10)
        buf.append("hello😀world")
        text = buf.text()
        self.assertLessEqual(len(text.encode("utf-8")), 10)
        self.assertNotIn("\ufffd", text)
        self.assertTrue(text.endswith("world"))
        buf.clear()
        self.assertEqual(buf.text(), "")

    def test_live_pty_open_write_resize_clear_reattach_and_close(self):
        async def scenario():
            with tempfile.TemporaryDirectory() as tmp:
                events: list[dict] = []
                host = TerminalHost(tmp, events.append, shell="/bin/sh", shell_args=())
                host._loop = asyncio.get_running_loop()
                try:
                    await host.handle_command({"op": "open", "terminalId": "default", "cols": 80, "rows": 24})
                    snapshots = [e for e in events if e.get("event") == "snapshot" and e.get("terminalId") == "default"]
                    self.assertEqual(len(snapshots), 1)
                    self.assertEqual(snapshots[0]["status"], "running")

                    await host.handle_command({
                        "op": "write",
                        "terminalId": "default",
                        "data": "echo RIPTIDE_PTY_OK\r",
                    })
                    for _ in range(60):
                        output = "".join(e.get("data", "") for e in events if e.get("event") == "output")
                        if "RIPTIDE_PTY_OK" in output:
                            break
                        await asyncio.sleep(0.05)
                    output = "".join(e.get("data", "") for e in events if e.get("event") == "output")
                    self.assertIn("RIPTIDE_PTY_OK", output)

                    # Re-opening returns snapshot with buffered history
                    await host.handle_command({"op": "open", "terminalId": "default", "cols": 100, "rows": 32})
                    reattach = [e for e in events if e.get("event") == "snapshot"][-1]
                    self.assertEqual(reattach["cols"], 100)
                    self.assertEqual(reattach["rows"], 32)
                    self.assertIn("RIPTIDE_PTY_OK", reattach["history"])

                    await host.handle_command({"op": "resize", "terminalId": "default", "cols": 90, "rows": 30})
                    self.assertEqual(host.sessions["default"].cols, 90)
                    self.assertEqual(host.sessions["default"].rows, 30)

                    await host.handle_command({"op": "clear", "terminalId": "default"})
                    self.assertTrue(any(e.get("event") == "cleared" for e in events))
                    self.assertEqual(host.sessions["default"].history.text(), "")

                    # Open a second concurrent terminal
                    await host.handle_command({"op": "open", "terminalId": "terminal-2", "cols": 80, "rows": 24})
                    self.assertEqual(set(host.sessions.keys()), {"default", "terminal-2"})

                    await host.handle_command({"op": "close", "terminalId": "default"})
                    self.assertTrue(any(e.get("event") == "closed" and e.get("terminalId") == "default" for e in events))
                    self.assertNotIn("default", host.sessions)
                finally:
                    await host.shutdown()

        asyncio.run(scenario())

    def test_ssh_acp_dispatches_riptide_terminal(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-terminal"}
            argv = [sys.executable, str(wrapper), "--workspace", tmp, "--enable-terminal", "--", "/missing-agent"]
            result = subprocess.run(
                argv,
                env=env,
                input='{"op":"ping"}\n',
                capture_output=True,
                text=True,
                timeout=8,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
            self.assertGreaterEqual(len(lines), 2)
            self.assertEqual(lines[0]["event"], "ready")
            self.assertEqual(lines[0]["workspace"], os.path.realpath(tmp))
            self.assertEqual(lines[1]["event"], "pong")

    def test_ssh_acp_rejects_riptide_terminal_when_disabled_or_with_sender(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-terminal"}
            # Existing owner key without --disable-terminal stays authorized (no lockout).
            owner_res = subprocess.run(
                [sys.executable, str(wrapper), "--workspace", tmp, "--", "/missing-agent"],
                env=env,
                input='{"op":"ping"}\n',
                capture_output=True,
                text=True,
                timeout=8,
            )
            self.assertEqual(owner_res.returncode, 0, owner_res.stderr)

            # Owner key with --disable-terminal is denied.
            disabled_res = subprocess.run(
                [sys.executable, str(wrapper), "--workspace", tmp, "--disable-terminal", "--", "/missing-agent"],
                env=env,
                input='{"op":"ping"}\n',
                capture_output=True,
                text=True,
                timeout=8,
            )
            self.assertNotEqual(disabled_res.returncode, 0)
            self.assertEqual(disabled_res.stdout.strip(), "")
            self.assertIn("not authorized", disabled_res.stderr.lower())

            # Restricted --sender key is ALWAYS denied even if --enable-terminal is passed.
            sender_res = subprocess.run(
                [
                    sys.executable, str(wrapper),
                    "--workspace", tmp,
                    "--enable-terminal",
                    "--sender", "Eric",
                    "--", "/missing-agent",
                ],
                env=env,
                input='{"op":"ping"}\n',
                capture_output=True,
                text=True,
                timeout=8,
            )
            self.assertNotEqual(sender_res.returncode, 0)
            self.assertEqual(sender_res.stdout.strip(), "")
            self.assertIn("not authorized", sender_res.stderr.lower())

            # Notification-device key is ALWAYS denied even if --enable-terminal is passed.
            notif_res = subprocess.run(
                [
                    sys.executable, str(wrapper),
                    "--workspace", tmp,
                    "--enable-terminal",
                    "--notification-device", "dev-1",
                    "--", "/missing-agent",
                ],
                env=env,
                input='{"op":"ping"}\n',
                capture_output=True,
                text=True,
                timeout=8,
            )
            self.assertNotEqual(notif_res.returncode, 0)
            self.assertEqual(notif_res.stdout.strip(), "")
            self.assertIn("only authorized to fetch a notification reply", notif_res.stderr.lower())


if __name__ == "__main__":
    unittest.main()

import asyncio
import os
from pathlib import Path
import socket
import sys
import tempfile
import unittest

from antigravity_dictation import DictationTerminal


FIXTURE = r'''
import sys
from pathlib import Path
import socket
import subprocess

service, directory, port = sys.argv[1:]
directory = Path(directory)
prompt = directory / "fixture.txt"
prompt.write_text("")
def editor():
    subprocess.run([sys.executable, "-I", service, "editor", str(directory / "prompt.sock"), str(prompt)], check=True)

assert sys.stdin.buffer.read(1) == b"\x07"
editor()
assert sys.stdin.buffer.read(5) == b"\x1b[15~"
with socket.create_connection(("127.0.0.1", int(port)), timeout=5) as audio:
    with audio.makefile("rb") as wire:
        pcm = wire.read()
assert pcm == b"\0" * 16000 + b"\x01\x02" * 800 + b"\0" * 32000, len(pcm)
assert sys.stdin.buffer.read(5) == b"\x1b[15~"
prompt.write_text("Hold this as an unsent draft.")
assert sys.stdin.buffer.read(1) == b"\x07"
editor()
assert sys.stdin.buffer.read() == b""
'''


@unittest.skipUnless(hasattr(socket, "SO_PEERCRED"), "requires Linux Unix socket credentials")
class AntigravityDictationTests(unittest.IsolatedAsyncioTestCase):
    async def test_delivers_audio_and_returns_draft_without_submitting(self):
        service = Path(__file__).resolve().with_name("antigravity_dictation.py")

        class FixtureTerminal(DictationTerminal):
            async def open_cli(self):
                return await asyncio.create_subprocess_exec(
                    sys.executable, "-c", FIXTURE, str(service), str(self.directory), str(self.mic_port),
                    stdin=asyncio.subprocess.PIPE, start_new_session=True,
                )

        with tempfile.TemporaryDirectory() as temp:
            terminal = FixtureTerminal(Path(temp), os.getuid(), os.getgid())
            result = await terminal.capture(b"\x01\x02" * 800)
        self.assertEqual(result, "Hold this as an unsent draft.")

    async def test_editor_draft_requires_matching_peer(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            draft_path = directory / "fixture.txt"
            draft_path.write_text("private draft")
            service = Path(__file__).resolve().with_name("antigravity_dictation.py")
            terminal = DictationTerminal(directory, os.getuid() + 1, os.getgid())
            async with await terminal.start():
                proc = await asyncio.create_subprocess_exec(sys.executable, "-I", str(service), "editor",
                                                            str(terminal.prompt_socket), str(draft_path))
                await proc.wait()
                with self.assertRaises(TimeoutError):
                    await asyncio.wait_for(terminal.drafts.get(), 0.1)

    async def test_microphone_rejects_a_different_host_account(self):
        terminal = DictationTerminal(Path("/unused"), os.getuid() + 1, os.getgid())
        async with await asyncio.start_server(terminal.request_microphone, "127.0.0.1", 0) as server:
            port = server.sockets[0].getsockname()[1]
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            try:
                self.assertEqual(await asyncio.wait_for(reader.read(1), 1), b"")
                self.assertTrue(terminal.microphones.empty())
            finally:
                writer.close()
                await writer.wait_closed()

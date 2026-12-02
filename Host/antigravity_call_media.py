"""Bridge the existing iPhone WebRTC call to private Linux audio devices."""

import asyncio
from contextlib import AsyncExitStack
from fractions import Fraction
import json
import os

from antigravity_dictation import RUNUSER, stop_process


PULSE = "/usr/bin/pulseaudio"
PACAT = "/usr/bin/pacat"
PACTL = "/usr/bin/pactl"
MIC = "riptide_microphone"
SPEAKER = "riptide_speaker"


def available():
    return all(os.access(path, os.X_OK) for path in (PULSE, PACAT, PACTL, "/usr/bin/arecord", "/usr/bin/aplay"))


async def stop_media_process(process):
    # Drain subprocess pipes while waiting for them to close, including on hangup.
    await asyncio.gather(stop_process(process), process.communicate())


class CallMedia:
    def __init__(self, directory, uid, gid):
        self.directory = directory
        self.uid, self.gid = uid, gid
        self.stack = AsyncExitStack()
        self.tasks = set()
        self.connected = False
        self.closed = False

    async def process(self, *args, **streams):
        streams.setdefault("stderr", asyncio.subprocess.DEVNULL)
        process = await asyncio.create_subprocess_exec(
            *RUNUSER, *args, cwd=self.directory, env=self.environment, start_new_session=True,
            **streams,
        )
        self.stack.push_async_callback(stop_media_process, process)
        return process

    async def pulse_command(self, *args):
        proc = await asyncio.create_subprocess_exec(*RUNUSER, PACTL, *args, cwd=self.directory, env=self.environment,
                                                   stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                                                   start_new_session=True)
        try:
            output, _ = await asyncio.wait_for(proc.communicate(), 2)
            if proc.returncode:
                raise OSError("Private PulseAudio server could not be reached")
            return output
        finally:
            await stop_process(proc)

    async def start(self, offer):
        from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription
        from aiortc.mediastreams import MediaStreamError
        from av import AudioFrame, AudioResampler

        pulse = self.directory / "audio"
        pulse.mkdir(mode=0o700)
        os.chown(pulse, self.uid, self.gid)
        address = pulse / "native"
        alsa = self.directory / "alsa.conf"
        alsa.write_text(f'''pcm.!default {{
    type pulse
    server "unix:{address}"
}}
''')
        self.environment = {
            "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "TERM": "xterm-256color",
            "ALSA_CONFIG_PATH": str(alsa), "PULSE_RUNTIME_PATH": str(pulse), "PULSE_SERVER": f"unix:{address}",
            "PULSE_SINK": SPEAKER, "PULSE_SOURCE": f"{MIC}.monitor",
        }
        daemon = await self.process(
            PULSE, "-n", "--daemonize=no", "--use-pid-file=no", "--exit-idle-time=-1", "--disable-shm=yes",
            "-L", f"module-native-protocol-unix socket={address} auth-cookie-enabled=false",
            "-L", f"module-null-sink sink_name={MIC} rate=16000 channels=1",
            "-L", f"module-null-sink sink_name={SPEAKER} rate=48000 channels=1",
            stdout=asyncio.subprocess.DEVNULL,
        )
        async with asyncio.timeout(5):
            while not address.is_socket():
                if daemon.returncode is not None:
                    raise OSError("Private PulseAudio server exited")
                await asyncio.sleep(0.05)
        await self.pulse_command("set-default-source", f"{MIC}.monitor")
        await self.pulse_command("set-default-sink", SPEAKER)
        playback = await self.process(PACAT, "--playback", "--raw", "--format=s16le", "--channels=1", "--rate=16000",
                                      "--latency-msec=40", f"--device={MIC}", stdin=asyncio.subprocess.PIPE,
                                      stdout=asyncio.subprocess.DEVNULL)
        speaker = await self.process(PACAT, "--record", "--raw", "--format=s16le", "--channels=1", "--rate=48000",
                                     "--latency-msec=40", f"--device={SPEAKER}.monitor", stdout=asyncio.subprocess.PIPE)

        class Speaker(AudioStreamTrack):
            async def recv(self):
                pts, time_base = await self.next_timestamp()
                samples = await speaker.stdout.readexactly(960 * 2)
                frame = AudioFrame(format="s16", layout="mono", samples=960)
                frame.planes[0].update(samples)
                frame.pts, frame.time_base, frame.sample_rate = pts, time_base, 48000
                return frame

            async def next_timestamp(self):
                # The call uses Opus at 48 kHz, with one frame per 20 ms.
                if not hasattr(self, "_cursor"):
                    self._cursor = 0
                    self._start = asyncio.get_running_loop().time()
                else:
                    self._cursor += 960
                    await asyncio.sleep(max(0, self._start + self._cursor / 48000 - asyncio.get_running_loop().time()))
                return self._cursor, Fraction(1, 48000)

        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.stack.push_async_callback(peer.close)

        async def microphone(track):
            resample = AudioResampler(format="s16", layout="mono", rate=16000)
            try:
                while not self.closed:
                    for frame in resample.resample(await track.recv()):
                        playback.stdin.write(bytes(frame.planes[0])[:frame.samples * 2])
                    await playback.stdin.drain()
            except (MediaStreamError, OSError, ValueError):
                # WebRTC tears down the inbound track on hangup.
                if peer.connectionState == "connected" and not self.closed:
                    self.connected = False

        @peer.on("track")
        def receive(track):
            if track.kind == "audio":
                task = asyncio.create_task(microphone(track))
                self.tasks.add(task)
                task.add_done_callback(self.tasks.discard)

        @peer.on("connectionstatechange")
        def changed():
            self.connected = peer.connectionState == "connected"

        await peer.setRemoteDescription(RTCSessionDescription(sdp=offer, type="offer"))
        peer.addTrack(Speaker())
        await peer.setLocalDescription(await peer.createAnswer())
        return peer.localDescription.sdp

    async def wait_for_voice_input(self, cli):
        sources = json.loads(await self.pulse_command("--format=json", "list", "sources"))
        microphone = next(source["index"] for source in sources if source.get("name") == f"{MIC}.monitor")
        async with asyncio.timeout(12):
            while cli.returncode is None:
                inputs = json.loads(await self.pulse_command("--format=json", "list", "source-outputs"))
                if any(stream.get("source") == microphone and stream.get("corked") is False for stream in inputs):
                    return
                await asyncio.sleep(0.2)
        raise OSError("Antigravity did not start voice mode")

    async def close(self):
        self.closed = True
        for task in self.tasks:
            task.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        await self.stack.aclose()

"""Bridge the existing iPhone WebRTC call to private Linux audio devices."""

import asyncio
from collections import Counter, deque
from contextlib import AsyncExitStack, suppress
from fractions import Fraction
import json
import os
from pathlib import Path
import stat
import struct
import time

from antigravity_dictation import RUNUSER, stop_process


PULSE = "/usr/bin/pulseaudio"
PACAT = "/usr/bin/pacat"
PACTL = "/usr/bin/pactl"
MIC = "riptide_microphone"
SPEAKER = "riptide_speaker"
SPEAKER_FRAME_SAMPLES = 960
SPEAKER_FRAME_BYTES = SPEAKER_FRAME_SAMPLES * 2
SPEAKER_MAX_BUFFERED_FRAMES = 6  # Cap pre-connect / silence backlog at 120 ms (6 x 20 ms frames).
SPEAKER_LIVE_MAX_BUFFERED_FRAMES = 25  # Allow 500 ms of voiced jitter headroom during live calls.
SPEAKER_SILENCE_PEAK = 100
SILENCE_FRAME = b"\0" * SPEAKER_FRAME_BYTES
DIAG_LOG = Path("/var/lib/riptide-hermes-voice/antigravity-call-media.log")
DIAG_MAX_BYTES = 128 * 1024


def pcm_peak(raw):
    """Return max absolute 16-bit little-endian sample magnitude."""
    length = len(raw) - (len(raw) % 2)
    if length <= 0:
        return 0
    samples = memoryview(raw)[:length].cast("h")
    return max(-min(samples), max(samples))


def summarize_sdp(sdp_text):
    """Extract non-sensitive audio codec lines and ICE candidate type counts from SDP."""
    codecs = []
    candidates = Counter()
    in_audio = False
    for line in (sdp_text or "").splitlines():
        if line.startswith("m="):
            in_audio = line.startswith("m=audio ")
        elif in_audio and line.startswith(("a=rtpmap:", "a=fmtp:")):
            codecs.append(line[2:])
        elif line.startswith("a=candidate:"):
            parts = line.split()
            if "typ" in parts:
                idx = parts.index("typ")
                if idx + 1 < len(parts):
                    candidates[parts[idx + 1]] += 1
    return {"audio_codecs": codecs[:12], "candidates": dict(sorted(candidates.items()))}


def append_media_diag(event, *, log_path=DIAG_LOG, **fields):
    """Append one numeric/non-sensitive diagnostic JSON line when the private log dir exists."""
    try:
        parent = Path(log_path).parent
        info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
            return
        path = Path(log_path)
        if path.exists():
            file_info = path.lstat()
            if not stat.S_ISREG(file_info.st_mode) or file_info.st_uid != os.geteuid():
                return
            if file_info.st_size > DIAG_MAX_BYTES:
                tail = path.read_bytes()[-(DIAG_MAX_BYTES // 2):]
                newline = tail.find(b"\n")
                trimmed = tail[newline + 1:] if newline != -1 else b""
                fd = os.open(path, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                with os.fdopen(fd, "wb") as handle:
                    handle.write(trimmed)
        line = json.dumps({"ts": round(time.time(), 3), "event": event, **fields}, separators=(",", ":")) + "\n"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as handle:
            handle.write(line)
    except OSError:
        pass


class SpeakerFrameBuffer:
    """Real-time PCM jitter buffer that trims silence aggressively while protecting live speech."""

    def __init__(self, max_frames=SPEAKER_MAX_BUFFERED_FRAMES, *, live_max_frames=SPEAKER_LIVE_MAX_BUFFERED_FRAMES):
        self._max_frames = max_frames
        self._live_max_frames = max(max_frames, live_max_frames)
        self._frames = deque()
        self._live = False
        self._eof = False
        self.dropped = 0
        self.voiced_dropped = 0

    def set_live(self, live=True):
        self._live = bool(live)
        if self._live:
            while len(self._frames) > 2 and pcm_peak(self._frames[0]) <= SPEAKER_SILENCE_PEAK:
                self._frames.popleft()
                self.dropped += 1

    def push(self, frame):
        if not self._live:
            if len(self._frames) >= self._max_frames:
                evicted = self._frames.popleft()
                self.dropped += 1
                if pcm_peak(evicted) > SPEAKER_SILENCE_PEAK:
                    self.voiced_dropped += 1
            self._frames.append(frame)
            return

        if len(self._frames) >= self._max_frames:
            if pcm_peak(frame) <= SPEAKER_SILENCE_PEAK:
                self.dropped += 1
                return
            if pcm_peak(self._frames[0]) <= SPEAKER_SILENCE_PEAK:
                self._frames.popleft()
                self.dropped += 1
        if len(self._frames) >= self._live_max_frames:
            evicted = self._frames.popleft()
            self.dropped += 1
            if pcm_peak(evicted) > SPEAKER_SILENCE_PEAK:
                self.voiced_dropped += 1
        self._frames.append(frame)

    def mark_eof(self):
        self._eof = True

    def pop_or_silence(self):
        if self._frames:
            return self._frames.popleft()
        if self._eof:
            return None
        return SILENCE_FRAME


async def pump_speaker(stream, buffer, frame_bytes=SPEAKER_FRAME_BYTES):
    """Continuously drain pacat --record so pre-connect silence never queues behind real speech."""
    try:
        while True:
            buffer.push(await stream.readexactly(frame_bytes))
    except (asyncio.IncompleteReadError, OSError, ValueError):
        buffer.mark_eof()


def available():
    return all(os.access(path, os.X_OK) for path in (PULSE, PACAT, PACTL, "/usr/bin/arecord", "/usr/bin/aplay"))


async def stop_media_process(process):
    # Drain subprocess pipes while waiting for them to close, including on hangup.
    await asyncio.gather(stop_process(process), process.communicate())


class CallMedia:
    def __init__(self, directory, uid, gid, *, call_id=None, diag_log=DIAG_LOG):
        self.directory = directory
        self.uid, self.gid = uid, gid
        self.call_id = call_id or ""
        self.diag_log = diag_log
        self.stack = AsyncExitStack()
        self.tasks = set()
        self.connected = False
        self.closed = False
        self.environment = None
        self._audio_ready = False
        self._playback = None
        self._speaker_buffer = None
        self._peer = None
        self._started_at = None
        self._stats = None

    def _diag(self, event, **fields):
        append_media_diag(event, log_path=self.diag_log, call=self.call_id[:8], **fields)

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

    async def prepare_audio(self):
        if self._audio_ready:
            return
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
        self._playback = await self.process(
            PACAT, "--playback", "--raw", "--format=s16le", "--channels=1", "--rate=16000",
            "--latency-msec=20", f"--device={MIC}", stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.DEVNULL,
        )
        speaker = await self.process(
            PACAT, "--record", "--raw", "--format=s16le", "--channels=1", "--rate=48000",
            "--latency-msec=20", "--process-time-msec=10", f"--device={SPEAKER}.monitor",
            stdout=asyncio.subprocess.PIPE,
        )
        self._speaker_buffer = SpeakerFrameBuffer()
        speaker_pump = asyncio.create_task(pump_speaker(speaker.stdout, self._speaker_buffer))
        self.tasks.add(speaker_pump)
        speaker_pump.add_done_callback(self.tasks.discard)
        self._audio_ready = True

    async def negotiate(self, offer):
        from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription
        from aiortc.mediastreams import MediaStreamError
        from av import AudioFrame, AudioResampler

        await self.prepare_audio()
        playback = self._playback
        speaker_buffer = self._speaker_buffer
        media = self
        started_at = time.monotonic()
        self._started_at = started_at
        stats = {
            "mic_frames": 0, "mic_voiced": 0, "mic_peak_in": 0, "mic_peak_out": 0, "mic_err": None,
            "spk_frames": 0, "spk_voiced": 0, "spk_peak": 0,
        }
        self._stats = stats

        class Speaker(AudioStreamTrack):
            async def recv(self):
                pts, time_base = await self.next_timestamp()
                if media.closed:
                    raise MediaStreamError
                if not getattr(self, "_live_marked", False):
                    self._live_marked = True
                    speaker_buffer.set_live(True)
                samples = speaker_buffer.pop_or_silence()
                if samples is None:
                    raise MediaStreamError
                stats["spk_frames"] += 1
                peak = pcm_peak(samples)
                if peak > stats["spk_peak"]:
                    stats["spk_peak"] = peak
                if peak > 300:
                    stats["spk_voiced"] += 1
                frame = AudioFrame(format="s16", layout="mono", samples=SPEAKER_FRAME_SAMPLES)
                frame.planes[0].update(samples)
                frame.pts, frame.time_base, frame.sample_rate = pts, time_base, 48000
                return frame

            async def next_timestamp(self):
                # The call uses Opus at 48 kHz, with one frame per 20 ms.
                now = asyncio.get_running_loop().time()
                if not hasattr(self, "_cursor"):
                    self._cursor = 0
                    self._start = now
                else:
                    self._cursor += SPEAKER_FRAME_SAMPLES
                    target = self._start + self._cursor / 48000
                    if now - target > 0.1:
                        # Re-anchor after an event-loop stall instead of firing synthetic silence bursts.
                        self._start = now - self._cursor / 48000
                    elif target > now:
                        await asyncio.sleep(target - now)
                return self._cursor, Fraction(1, 48000)

        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self._peer = peer
        self.stack.push_async_callback(peer.close)

        async def microphone(track):
            resample = AudioResampler(format="s16", layout="mono", rate=16000)
            first = True
            try:
                while not self.closed:
                    incoming = await track.recv()
                    if first:
                        first = False
                        self._diag(
                            "mic_first",
                            t_ms=round((time.monotonic() - started_at) * 1000),
                            fmt=incoming.format.name,
                            layout=incoming.layout.name,
                            rate=incoming.sample_rate,
                            samples=incoming.samples,
                            pts=incoming.pts,
                        )
                    in_peak = pcm_peak(bytes(incoming.planes[0]))
                    if in_peak > stats["mic_peak_in"]:
                        stats["mic_peak_in"] = in_peak
                    for frame in resample.resample(incoming):
                        raw = bytes(frame.planes[0])[:frame.samples * 2]
                        stats["mic_frames"] += 1
                        out_peak = pcm_peak(raw)
                        if out_peak > stats["mic_peak_out"]:
                            stats["mic_peak_out"] = out_peak
                        if out_peak > 300:
                            stats["mic_voiced"] += 1
                        playback.stdin.write(raw)
                    await playback.stdin.drain()
            except (MediaStreamError, OSError, ValueError) as exc:
                stats["mic_err"] = f"{type(exc).__name__}:{exc}"[:160]
                # WebRTC tears down the inbound track on hangup.
                if peer.connectionState == "connected" and not self.closed:
                    self.connected = False
            except Exception as exc:
                stats["mic_err"] = f"{type(exc).__name__}:{exc}"[:160]
                if peer.connectionState == "connected" and not self.closed:
                    self.connected = False

        async def report_stats():
            try:
                while not self.closed:
                    await asyncio.sleep(2.0)
                    if self.closed:
                        break
                    self._diag(
                        "stats",
                        t_ms=round((time.monotonic() - started_at) * 1000),
                        conn=peer.connectionState,
                        ice=peer.iceConnectionState,
                        playback_rc=playback.returncode,
                        spk_dropped=speaker_buffer.dropped,
                        spk_voiced_dropped=speaker_buffer.voiced_dropped,
                        **stats,
                    )
            except asyncio.CancelledError:
                pass

        @peer.on("track")
        def receive(track):
            if track.kind == "audio":
                task = asyncio.create_task(microphone(track))
                self.tasks.add(task)
                task.add_done_callback(self.tasks.discard)

        @peer.on("connectionstatechange")
        def changed():
            self.connected = peer.connectionState == "connected"
            self._diag(
                "state",
                t_ms=round((time.monotonic() - started_at) * 1000),
                conn=peer.connectionState,
                ice=peer.iceConnectionState,
            )

        @peer.on("iceconnectionstatechange")
        def ice_changed():
            self._diag(
                "ice",
                t_ms=round((time.monotonic() - started_at) * 1000),
                conn=peer.connectionState,
                ice=peer.iceConnectionState,
            )

        await peer.setRemoteDescription(RTCSessionDescription(sdp=offer, type="offer"))
        peer.addTrack(Speaker())
        await peer.setLocalDescription(await peer.createAnswer())
        answer = peer.localDescription.sdp
        self._diag("negotiate", offer=summarize_sdp(offer), answer=summarize_sdp(answer))
        reporter = asyncio.create_task(report_stats())
        self.tasks.add(reporter)
        reporter.add_done_callback(self.tasks.discard)
        return answer

    async def start(self, offer):
        await self.prepare_audio()
        return await self.negotiate(offer)

    async def wait_for_voice_input(self, cli, *, retry=None, retry_interval=0.6):
        sources = json.loads(await self.pulse_command("--format=json", "list", "sources"))
        microphone = next(source["index"] for source in sources if source.get("name") == f"{MIC}.monitor")
        loop = asyncio.get_running_loop()
        last_retry = loop.time()
        async with asyncio.timeout(12):
            while cli.returncode is None:
                inputs = json.loads(await self.pulse_command("--format=json", "list", "source-outputs"))
                if any(stream.get("source") == microphone and stream.get("corked") is False for stream in inputs):
                    return
                if retry is not None and loop.time() - last_retry >= retry_interval:
                    await retry()
                    last_retry = loop.time()
                await asyncio.sleep(0.2)
        raise OSError("Antigravity did not start voice mode")

    async def close(self):
        self.closed = True
        if self._stats is not None and self._started_at is not None:
            self._diag(
                "close",
                t_ms=round((time.monotonic() - self._started_at) * 1000),
                conn=self._peer.connectionState if self._peer else None,
                ice=self._peer.iceConnectionState if self._peer else None,
                playback_rc=self._playback.returncode if self._playback else None,
                spk_dropped=self._speaker_buffer.dropped if self._speaker_buffer else 0,
                spk_voiced_dropped=self._speaker_buffer.voiced_dropped if self._speaker_buffer else 0,
                **self._stats,
            )
        for task in self.tasks:
            task.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        await self.stack.aclose()

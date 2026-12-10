"""Bridge the existing iPhone WebRTC call directly to Antigravity's voice CLI audio streams."""

import asyncio
from collections import Counter, deque
from contextlib import AsyncExitStack, suppress
from fractions import Fraction
import json
import os
from pathlib import Path
import socket
import stat
import struct
import time

from antigravity_dictation import PYTHON, RUNUSER, stop_process


SPEAKER_RATE = 48000
SPEAKER_FRAME_SAMPLES = 960
SPEAKER_FRAME_BYTES = SPEAKER_FRAME_SAMPLES * 2
SPEAKER_MAX_BUFFERED_FRAMES = 6  # Cap pre-connect backlog at 120 ms (6 x 20 ms frames).
SPEAKER_LIVE_MAX_BUFFERED_FRAMES = 8  # Cap live speaker headroom at 160 ms (8 x 20 ms frames).
SPEAKER_PREROLL_FRAMES = 3  # 60 ms utterance cushion eliminates first-word underruns.
SPEAKER_SILENCE_PEAK = 100
SILENCE_FRAME = b"\0" * SPEAKER_FRAME_BYTES
MIC_DEFAULT_RATE = 16000
MIC_MAX_BUFFERED_FRAMES = 12  # Cap mic queue at 240 ms so latency never backs up.
MIC_STARTUP_MUTE_FRAMES = 6  # 120 ms mute to swallow CallKit/AudioUnit activation pops.
MIC_STARTUP_FADE_FRAMES = 2  # 40 ms linear ramp after startup mute.
SUPPORTED_AUDIO_RATES = frozenset((8000, 16000, 22050, 24000, 32000, 44100, 48000))
SUPPORTED_CHANNELS = frozenset((1, 2))
MAX_SHIM_CHUNK_BYTES = 65536
DIAG_LOG = Path("/var/lib/riptide-hermes-voice/antigravity-call-media.log")
DIAG_MAX_BYTES = 128 * 1024

PAREC_SHIM = """#!{python} -IB
import socket, struct, sys

rate, channels = 16000, 1
args = sys.argv[1:]
i = 0
while i < len(args):
    arg = args[i]
    if arg.startswith("--rate="):
        rate = int(arg.split("=", 1)[1])
    elif arg == "--rate" and i + 1 < len(args):
        rate = int(args[i + 1]); i += 1
    elif arg.startswith("--channels="):
        channels = int(arg.split("=", 1)[1])
    elif arg == "--channels" and i + 1 < len(args):
        channels = int(args[i + 1]); i += 1
    i += 1

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    sock.connect({socket_path!r})
    sock.sendall(struct.pack("<II", rate, channels))
    out = sys.stdout.buffer
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            break
        out.write(chunk)
        out.flush()
except (BrokenPipeError, ConnectionError, OSError):
    pass
finally:
    sock.close()
"""

PAPLAY_SHIM = """#!{python} -IB
import socket, struct, sys

rate, channels = 24000, 1
args = sys.argv[1:]
i = 0
while i < len(args):
    arg = args[i]
    if arg.startswith("--rate="):
        rate = int(arg.split("=", 1)[1])
    elif arg == "--rate" and i + 1 < len(args):
        rate = int(args[i + 1]); i += 1
    elif arg.startswith("--channels="):
        channels = int(arg.split("=", 1)[1])
    elif arg == "--channels" and i + 1 < len(args):
        channels = int(args[i + 1]); i += 1
    i += 1

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    sock.connect({socket_path!r})
    sock.sendall(struct.pack("<II", rate, channels))
    inp = sys.stdin.buffer
    chunk_bytes = max(320, (rate // 50) * channels * 2)
    while True:
        chunk = inp.read(chunk_bytes)
        if not chunk:
            sock.sendall(struct.pack("<I", 0))
            sock.recv(1)
            break
        sock.sendall(struct.pack("<I", len(chunk)) + chunk)
        if not sock.recv(1):
            break
except (BrokenPipeError, ConnectionError, OSError):
    pass
finally:
    sock.close()
"""


def pcm_peak(raw):
    """Return max absolute 16-bit little-endian sample magnitude."""
    length = len(raw) - (len(raw) % 2)
    if length <= 0:
        return 0
    samples = memoryview(raw)[:length].cast("h")
    return max(-min(samples), max(samples))


def scale_pcm(raw, gain):
    """Scale 16-bit little-endian PCM by gain in [0.0, 1.0]."""
    if gain <= 0.0:
        return b"\0" * len(raw)
    if gain >= 1.0:
        return raw
    length = len(raw) - (len(raw) % 2)
    if length <= 0:
        return raw
    samples = memoryview(raw)[:length].cast("h")
    scaled = struct.pack(f"<{len(samples)}h", *(int(sample * gain) for sample in samples))
    return scaled if length == len(raw) else scaled + raw[length:]


def strip_mdns_candidates(sdp_text):
    """Drop unresolvable .local mDNS ICE host candidates so aioice skips 1-2s DNS timeouts."""
    if not sdp_text:
        return sdp_text
    eol = "\r\n" if "\r\n" in sdp_text else "\n"
    trailing = sdp_text.endswith(("\r\n", "\n"))
    kept = []
    for line in sdp_text.splitlines():
        if line.startswith("a=candidate:"):
            parts = line.split()
            if len(parts) >= 5 and parts[4].lower().endswith(".local"):
                continue
        kept.append(line)
    return eol.join(kept) + (eol if trailing else "")


def ensure_opus_fec_sdp(sdp_text):
    """Advertise useinbandfec=1 on Opus in the SDP answer so iOS recovers single-packet loss."""
    if not sdp_text:
        return sdp_text
    eol = "\r\n" if "\r\n" in sdp_text else "\n"
    trailing = sdp_text.endswith(("\r\n", "\n"))
    lines = sdp_text.splitlines()
    opus_pt = None
    in_audio = False
    for line in lines:
        if line.startswith("m="):
            in_audio = line.startswith("m=audio ")
        elif in_audio and line.startswith("a=rtpmap:") and " opus/48000/" in line.lower():
            opus_pt = line[len("a=rtpmap:"):].split()[0]
            break
    if opus_pt is None:
        return sdp_text
    fmtp_prefix = f"a=fmtp:{opus_pt} "
    has_fmtp = any(line.startswith(fmtp_prefix) for line in lines)
    updated = []
    inserted = False
    for line in lines:
        if line.startswith(fmtp_prefix):
            if "useinbandfec=1" not in line:
                line = f"{line};useinbandfec=1"
            updated.append(line)
            continue
        updated.append(line)
        if not has_fmtp and not inserted and line.startswith(f"a=rtpmap:{opus_pt} "):
            updated.append(f"a=fmtp:{opus_pt} minptime=10;useinbandfec=1")
            inserted = True
    return eol.join(updated) + (eol if trailing else "")


def answer_uses_opus(sdp_text):
    """Return True when Opus is the primary negotiated audio codec in the SDP answer."""
    in_audio = False
    primary_pt = None
    for line in (sdp_text or "").splitlines():
        if line.startswith("m="):
            in_audio = line.startswith("m=audio ")
            if in_audio:
                parts = line.split()
                primary_pt = parts[3] if len(parts) > 3 else None
        elif in_audio and primary_pt and line.startswith(f"a=rtpmap:{primary_pt} "):
            return "opus/48000/" in line.lower()
    return False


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


def peer_uid(writer):
    """Return the kernel peer UID on Linux Unix sockets, or None where unavailable."""
    if not hasattr(socket, "SO_PEERCRED"):
        return None
    peer = writer.get_extra_info("socket")
    if peer is None:
        return None
    _, uid, _ = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    return uid


class SpeakerFrameBuffer:
    """Bounded real-time PCM buffer with async backpressure, utterance pre-roll, and instant barge-in flush."""

    def __init__(self, max_frames=SPEAKER_MAX_BUFFERED_FRAMES, *, live_max_frames=SPEAKER_LIVE_MAX_BUFFERED_FRAMES,
                 preroll_frames=SPEAKER_PREROLL_FRAMES):
        self._max_frames = max_frames
        self._live_max_frames = max(max_frames, live_max_frames)
        self._preroll_frames = max(1, min(preroll_frames, self._live_max_frames))
        self._frames = deque()
        self._live = False
        self._eof = False
        self._priming = True
        self._priming_ticks = 0
        self._utterance_ended = False
        self._space = asyncio.Event()
        self._space.set()
        self.dropped = 0
        self.voiced_dropped = 0

    def _update_space(self):
        limit = self._live_max_frames if self._live else self._max_frames
        if self._eof or not self._live or len(self._frames) < limit:
            self._space.set()
        else:
            self._space.clear()

    def set_live(self, live=True):
        self._live = bool(live)
        if self._live:
            while len(self._frames) > 2 and pcm_peak(self._frames[0]) <= SPEAKER_SILENCE_PEAK:
                self._frames.popleft()
                self.dropped += 1
        self._update_space()

    def begin_utterance(self):
        self._utterance_ended = False

    def end_utterance(self):
        self._utterance_ended = True

    def push(self, frame):
        """Non-blocking push used before live streaming or in synchronous callers."""
        if not self._live:
            if len(self._frames) >= self._max_frames:
                evicted = self._frames.popleft()
                self.dropped += 1
                if pcm_peak(evicted) > SPEAKER_SILENCE_PEAK:
                    self.voiced_dropped += 1
            self._frames.append(frame)
            self._update_space()
            return

        if len(self._frames) >= self._live_max_frames:
            evicted = self._frames.popleft()
            self.dropped += 1
            if pcm_peak(evicted) > SPEAKER_SILENCE_PEAK:
                self.voiced_dropped += 1
        self._frames.append(frame)
        self._update_space()

    async def put(self, frame):
        """Backpressured push during live calls so speech frames are paced rather than dropped."""
        if self._eof:
            return
        if not self._live:
            self.push(frame)
            return
        while self._live and not self._eof and len(self._frames) >= self._live_max_frames:
            self._space.clear()
            await self._space.wait()
        if self._eof:
            return
        self._frames.append(frame)
        self._update_space()

    def clear(self):
        """Drop queued frames immediately (e.g. on barge-in when paplay is terminated)."""
        if self._frames:
            self._frames.clear()
        self._priming = True
        self._priming_ticks = 0
        self._utterance_ended = False
        self._update_space()

    def mark_eof(self):
        self._eof = True
        self._utterance_ended = True
        self._space.set()

    def pop_or_silence(self):
        if not self._frames:
            self._priming = True
            self._priming_ticks = 0
            if self._eof:
                return None
            return SILENCE_FRAME
        if self._live and not self._eof and self._priming:
            if (len(self._frames) < self._preroll_frames
                    and not self._utterance_ended
                    and self._priming_ticks < self._preroll_frames):
                self._priming_ticks += 1
                return SILENCE_FRAME
            self._priming = False
            self._priming_ticks = 0
        frame = self._frames.popleft()
        self._update_space()
        return frame


async def pump_speaker(stream, buffer, frame_bytes=SPEAKER_FRAME_BYTES):
    """Continuously drain a raw PCM stream into SpeakerFrameBuffer."""
    try:
        while True:
            buffer.push(await stream.readexactly(frame_bytes))
    except (asyncio.IncompleteReadError, OSError, ValueError):
        buffer.mark_eof()


def available():
    return os.access(PYTHON, os.X_OK)


async def stop_media_process(process):
    # Drain subprocess pipes while waiting for them to close, including on hangup.
    await asyncio.gather(stop_process(process), process.communicate())


class CallMedia:
    def __init__(self, directory, uid, gid, *, call_id=None, diag_log=DIAG_LOG):
        self.directory = Path(directory)
        self.uid, self.gid = uid, gid
        self.call_id = call_id or ""
        self.diag_log = diag_log
        self.stack = AsyncExitStack()
        self.tasks = set()
        self.connected = False
        self.closed = False
        self.environment = None
        self._audio_ready = False
        self._speaker_buffer = None
        self._peer = None
        self._started_at = None
        self._stats = None
        self._mic_connected = asyncio.Event()
        self._mic_ready = asyncio.Event()
        self._mic_queue = deque(maxlen=MIC_MAX_BUFFERED_FRAMES)
        self._mic_rate = MIC_DEFAULT_RATE
        self._mic_channels = 1
        self._mic_live = False
        self._mic_generation = 0
        self._spk_generation = 0
        self._spk_aborts = 0
        self._spk_in_frames = 0
        self._mic_dropped = 0

    def _diag(self, event, **fields):
        append_media_diag(event, log_path=self.diag_log, call=self.call_id[:8], **fields)

    def _track_task(self, coro):
        task = asyncio.create_task(coro)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)
        return task

    async def process(self, *args, **streams):
        streams.setdefault("stderr", asyncio.subprocess.DEVNULL)
        process = await asyncio.create_subprocess_exec(
            *RUNUSER, *args, cwd=self.directory, env=self.environment, start_new_session=True,
            **streams,
        )
        self.stack.push_async_callback(stop_media_process, process)
        return process

    def _write_shim(self, path, content):
        path.write_text(content, encoding="ascii")
        os.chown(path, -1, self.gid)
        path.chmod(0o750)

    def _check_peer(self, writer):
        uid = peer_uid(writer)
        return uid is None or uid == self.uid

    async def _accept_mic(self, reader, writer):
        try:
            if self.closed or not self._check_peer(writer):
                return
            header = await asyncio.wait_for(reader.readexactly(8), 2)
            rate, channels = struct.unpack("<II", header)
            if rate not in SUPPORTED_AUDIO_RATES or channels not in SUPPORTED_CHANNELS:
                return
            self._mic_generation += 1
            generation = self._mic_generation
            self._mic_rate = rate
            self._mic_channels = channels
            self._mic_queue.clear()
            self._mic_connected.set()

            frame_bytes = (rate // 50) * channels * 2
            silence = b"\0" * frame_bytes
            loop = asyncio.get_running_loop()
            idle_start = loop.time()
            idle_ticks = 0
            while not self.closed and generation == self._mic_generation:
                if self._mic_queue:
                    chunk = self._mic_queue.popleft()
                    writer.write(chunk)
                    await writer.drain()
                    continue
                if not self._mic_live:
                    writer.write(silence)
                    await writer.drain()
                    idle_ticks += 1
                    target = idle_start + idle_ticks * 0.02
                    now = loop.time()
                    if target > now:
                        self._mic_ready.clear()
                        with suppress(TimeoutError):
                            await asyncio.wait_for(self._mic_ready.wait(), target - now)
                    elif now - target > 0.5:
                        idle_start = now - idle_ticks * 0.02
                    continue
                self._mic_ready.clear()
                try:
                    await asyncio.wait_for(self._mic_ready.wait(), 0.06)
                except TimeoutError:
                    writer.write(silence)
                    await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError, OSError, TimeoutError):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async def _accept_spk(self, reader, writer):
        from av import AudioFrame, AudioResampler

        generation = None
        graceful = False
        try:
            if self.closed or not self._check_peer(writer):
                return
            header = await asyncio.wait_for(reader.readexactly(8), 2)
            rate, channels = struct.unpack("<II", header)
            if rate not in SUPPORTED_AUDIO_RATES or channels not in SUPPORTED_CHANNELS:
                return
            self._spk_generation += 1
            generation = self._spk_generation
            if self._speaker_buffer is not None:
                self._speaker_buffer.begin_utterance()
            in_samples = rate // 50
            in_bytes = in_samples * channels * 2
            layout = "mono" if channels == 1 else "stereo"
            resampler = (
                None if rate == SPEAKER_RATE and channels == 1
                else AudioResampler(format="s16", layout="mono", rate=SPEAKER_RATE, frame_size=SPEAKER_FRAME_SAMPLES)
            )
            pts = 0
            pcm_buf = bytearray()
            while not self.closed and generation == self._spk_generation:
                (chunk_len,) = struct.unpack("<I", await reader.readexactly(4))
                if chunk_len == 0:
                    graceful = True
                    if resampler is not None:
                        if pcm_buf:
                            pad = in_bytes - len(pcm_buf)
                            pcm_buf.extend(b"\0" * pad)
                            frame = AudioFrame(format="s16", layout=layout, samples=in_samples)
                            frame.planes[0].update(bytes(pcm_buf))
                            frame.pts, frame.time_base, frame.sample_rate = pts, Fraction(1, rate), rate
                            pts += in_samples
                            pcm_buf.clear()
                            for out in resampler.resample(frame):
                                raw = bytes(out.planes[0])[:out.samples * 2]
                                if len(raw) == SPEAKER_FRAME_BYTES:
                                    await self._speaker_buffer.put(raw)
                                    self._spk_in_frames += 1
                        for out in resampler.resample(None):
                            raw = bytes(out.planes[0])[:out.samples * 2]
                            if raw:
                                if len(raw) < SPEAKER_FRAME_BYTES:
                                    raw += b"\0" * (SPEAKER_FRAME_BYTES - len(raw))
                                await self._speaker_buffer.put(raw[:SPEAKER_FRAME_BYTES])
                                self._spk_in_frames += 1
                    elif pcm_buf:
                        pcm_buf.extend(b"\0" * (SPEAKER_FRAME_BYTES - len(pcm_buf)))
                        await self._speaker_buffer.put(bytes(pcm_buf[:SPEAKER_FRAME_BYTES]))
                        self._spk_in_frames += 1
                    if self._speaker_buffer is not None:
                        self._speaker_buffer.end_utterance()
                    writer.write(b"\x01")
                    await writer.drain()
                    break
                if chunk_len > MAX_SHIM_CHUNK_BYTES:
                    break
                chunk = await reader.readexactly(chunk_len)
                pcm_buf.extend(chunk)
                while len(pcm_buf) >= in_bytes and not self.closed and generation == self._spk_generation:
                    piece = bytes(pcm_buf[:in_bytes])
                    del pcm_buf[:in_bytes]
                    if resampler is None:
                        await self._speaker_buffer.put(piece)
                        self._spk_in_frames += 1
                    else:
                        frame = AudioFrame(format="s16", layout=layout, samples=in_samples)
                        frame.planes[0].update(piece)
                        frame.pts, frame.time_base, frame.sample_rate = pts, Fraction(1, rate), rate
                        pts += in_samples
                        for out in resampler.resample(frame):
                            raw = bytes(out.planes[0])[:out.samples * 2]
                            if len(raw) == SPEAKER_FRAME_BYTES:
                                await self._speaker_buffer.put(raw)
                                self._spk_in_frames += 1
                if self.closed or generation != self._spk_generation:
                    break
                writer.write(b"\x01")
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError, OSError, TimeoutError, ValueError):
            pass
        finally:
            if generation is not None and not graceful and generation == self._spk_generation and not self.closed:
                # paplay exited without graceful EOF (e.g. barge-in SIGTERM); flush stale speech immediately.
                self._spk_aborts += 1
                if self._speaker_buffer is not None:
                    self._speaker_buffer.clear()
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async def prepare_audio(self):
        if self._audio_ready:
            return
        audio = self.directory / "audio"
        audio.mkdir(mode=0o750)
        os.chown(audio, -1, self.gid)
        bin_dir = self.directory / "bin"
        bin_dir.mkdir(mode=0o750)
        os.chown(bin_dir, -1, self.gid)

        mic_socket = audio / "mic.sock"
        spk_socket = audio / "spk.sock"
        self._speaker_buffer = SpeakerFrameBuffer()

        mic_server = await asyncio.start_unix_server(self._accept_mic, path=mic_socket)
        await self.stack.enter_async_context(mic_server)
        os.chown(mic_socket, -1, self.gid)
        mic_socket.chmod(0o660)

        spk_server = await asyncio.start_unix_server(self._accept_spk, path=spk_socket)
        await self.stack.enter_async_context(spk_server)
        os.chown(spk_socket, -1, self.gid)
        spk_socket.chmod(0o660)

        self._write_shim(bin_dir / "parec", PAREC_SHIM.format(python=PYTHON, socket_path=str(mic_socket)))
        self._write_shim(bin_dir / "paplay", PAPLAY_SHIM.format(python=PYTHON, socket_path=str(spk_socket)))

        self.environment = {
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "TERM": "xterm-256color",
            "PULSE_SERVER": f"unix:{audio / 'pulse-disabled'}",
        }
        self._audio_ready = True

    async def negotiate(self, offer):
        from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription
        from aiortc.mediastreams import MediaStreamError
        from av import AudioFrame, AudioResampler, CodecContext

        # Prioritize the lightweight (<2% CPU) audio bridge over agy/background tasks when permitted.
        if hasattr(os, "nice") and os.geteuid() == 0:
            with suppress(OSError):
                cur = os.nice(0)
                if cur > -15:
                    os.nice(-15 - cur)

        await self.prepare_audio()
        speaker_buffer = self._speaker_buffer
        media = self
        started_at = time.monotonic()
        self._started_at = started_at
        stats = {
            "mic_frames": 0, "mic_voiced": 0, "mic_peak_in": 0, "mic_peak_out": 0, "mic_err": None,
            "spk_frames": 0, "spk_voiced": 0, "spk_peak": 0,
        }
        self._stats = stats
        inline_opus_enabled = [False]

        class Speaker(AudioStreamTrack):
            def __init__(self):
                super().__init__()
                self._codec = None
                self._enc_pts = 0
                self._first_pkt_pts = None
                self._pending_packets = deque()

            def _ensure_opus(self):
                if self._codec is None:
                    codec = CodecContext.create("libopus", "w")
                    codec.bit_rate = 48000
                    codec.format = "s16"
                    codec.layout = "mono"
                    codec.sample_rate = SPEAKER_RATE
                    codec.time_base = Fraction(1, SPEAKER_RATE)
                    codec.options = {"application": "voip", "fec": "1", "packet_loss": "10"}
                    self._codec = codec
                return self._codec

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
                if inline_opus_enabled[0]:
                    # Encode Opus inline (0.2ms) as an av.Packet to bypass aiortc's run_in_executor thread hops.
                    codec = self._ensure_opus()
                    raw_in = samples
                    while not self._pending_packets:
                        frame = AudioFrame(format="s16", layout="mono", samples=SPEAKER_FRAME_SAMPLES)
                        frame.planes[0].update(raw_in)
                        frame.pts = self._enc_pts
                        frame.time_base = Fraction(1, SPEAKER_RATE)
                        frame.sample_rate = SPEAKER_RATE
                        self._enc_pts += SPEAKER_FRAME_SAMPLES
                        packets = codec.encode(frame)
                        if packets:
                            self._pending_packets.extend(packets)
                        else:
                            raw_in = SILENCE_FRAME
                    packet = self._pending_packets.popleft()
                    if self._first_pkt_pts is None:
                        self._first_pkt_pts = packet.pts
                    packet.pts = packet.pts - self._first_pkt_pts
                    packet.time_base = Fraction(1, SPEAKER_RATE)
                    return packet
                frame = AudioFrame(format="s16", layout="mono", samples=SPEAKER_FRAME_SAMPLES)
                frame.planes[0].update(samples)
                frame.pts, frame.time_base, frame.sample_rate = pts, time_base, SPEAKER_RATE
                return frame

            async def next_timestamp(self):
                # The call uses Opus at 48 kHz, with one frame per 20 ms.
                now = asyncio.get_running_loop().time()
                if not hasattr(self, "_cursor"):
                    self._cursor = 0
                    self._start = now
                else:
                    self._cursor += SPEAKER_FRAME_SAMPLES
                    target = self._start + self._cursor / SPEAKER_RATE
                    if now - target > 1.0:
                        # Only re-anchor after a long freeze; allow short scheduling jitter to catch up to 50 fps.
                        self._start = now - self._cursor / SPEAKER_RATE
                    elif target > now:
                        await asyncio.sleep(target - now)
                return self._cursor, Fraction(1, SPEAKER_RATE)

        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self._peer = peer
        self.stack.push_async_callback(peer.close)

        async def microphone(track):
            target_rate = self._mic_rate
            target_channels = self._mic_channels
            target_layout = "mono" if target_channels == 1 else "stereo"
            resample = AudioResampler(
                format="s16", layout=target_layout, rate=target_rate, frame_size=target_rate // 50,
            )
            first = True
            startup_index = 0
            try:
                while not self.closed:
                    incoming = await track.recv()
                    if self._mic_rate != target_rate or self._mic_channels != target_channels:
                        target_rate = self._mic_rate
                        target_channels = self._mic_channels
                        target_layout = "mono" if target_channels == 1 else "stereo"
                        resample = AudioResampler(
                            format="s16", layout=target_layout, rate=target_rate, frame_size=target_rate // 50,
                        )
                    valid_in_bytes = incoming.samples * incoming.layout.nb_channels * 2
                    if first:
                        first = False
                        self._mic_live = True
                        self._diag(
                            "mic_first",
                            t_ms=round((time.monotonic() - started_at) * 1000),
                            fmt=incoming.format.name,
                            layout=incoming.layout.name,
                            rate=incoming.sample_rate,
                            samples=incoming.samples,
                            pts=incoming.pts,
                        )
                    in_peak = pcm_peak(bytes(incoming.planes[0])[:valid_in_bytes])
                    if in_peak > stats["mic_peak_in"]:
                        stats["mic_peak_in"] = in_peak
                    for frame in resample.resample(incoming):
                        raw = bytes(frame.planes[0])[:frame.samples * target_channels * 2]
                        if startup_index < MIC_STARTUP_MUTE_FRAMES:
                            raw = b"\0" * len(raw)
                        elif startup_index < MIC_STARTUP_MUTE_FRAMES + MIC_STARTUP_FADE_FRAMES:
                            step = startup_index - MIC_STARTUP_MUTE_FRAMES + 1
                            raw = scale_pcm(raw, step / (MIC_STARTUP_FADE_FRAMES + 1))
                        startup_index += 1
                        stats["mic_frames"] += 1
                        out_peak = pcm_peak(raw)
                        if out_peak > stats["mic_peak_out"]:
                            stats["mic_peak_out"] = out_peak
                        if out_peak > 300:
                            stats["mic_voiced"] += 1
                        if len(self._mic_queue) == self._mic_queue.maxlen:
                            self._mic_dropped += 1
                        self._mic_queue.append(raw)
                        self._mic_ready.set()
            except (MediaStreamError, OSError, ValueError) as exc:
                stats["mic_err"] = f"{type(exc).__name__}:{exc}"[:160]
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
                        mic_dropped=self._mic_dropped,
                        spk_in_frames=self._spk_in_frames,
                        spk_dropped=speaker_buffer.dropped,
                        spk_voiced_dropped=speaker_buffer.voiced_dropped,
                        spk_aborts=self._spk_aborts,
                        **stats,
                    )
            except asyncio.CancelledError:
                pass

        @peer.on("track")
        def receive(track):
            if track.kind == "audio":
                self._track_task(microphone(track))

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

        clean_offer = strip_mdns_candidates(offer)
        await peer.setRemoteDescription(RTCSessionDescription(sdp=clean_offer, type="offer"))
        peer.addTrack(Speaker())
        await peer.setLocalDescription(await peer.createAnswer())
        answer = ensure_opus_fec_sdp(peer.localDescription.sdp)
        inline_opus_enabled[0] = answer_uses_opus(answer)
        self._diag("negotiate", offer=summarize_sdp(offer), answer=summarize_sdp(answer), inline_opus=inline_opus_enabled[0])
        self._track_task(report_stats())
        return answer

    async def start(self, offer):
        await self.prepare_audio()
        return await self.negotiate(offer)

    async def wait_for_voice_input(self, cli, *, retry=None, retry_interval=0.6):
        loop = asyncio.get_running_loop()
        last_retry = loop.time()
        async with asyncio.timeout(12):
            while cli.returncode is None:
                if self._mic_connected.is_set():
                    return
                remaining = retry_interval - (loop.time() - last_retry) if retry is not None else 0.2
                wait_for = max(0.02, min(0.2, remaining))
                with suppress(TimeoutError):
                    await asyncio.wait_for(self._mic_connected.wait(), wait_for)
                    return
                if retry is not None and loop.time() - last_retry >= retry_interval:
                    await retry()
                    last_retry = loop.time()
        raise OSError("Antigravity did not start voice mode")

    async def close(self):
        self.closed = True
        self._mic_ready.set()
        if self._speaker_buffer is not None:
            self._speaker_buffer.mark_eof()
        if self._stats is not None and self._started_at is not None:
            self._diag(
                "close",
                t_ms=round((time.monotonic() - self._started_at) * 1000),
                conn=self._peer.connectionState if self._peer else None,
                ice=self._peer.iceConnectionState if self._peer else None,
                mic_dropped=self._mic_dropped,
                spk_in_frames=self._spk_in_frames,
                spk_dropped=self._speaker_buffer.dropped if self._speaker_buffer else 0,
                spk_voiced_dropped=self._speaker_buffer.voiced_dropped if self._speaker_buffer else 0,
                spk_aborts=self._spk_aborts,
                **self._stats,
            )
        for task in list(self.tasks):
            task.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        await self.stack.aclose()

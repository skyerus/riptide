import asyncio
import json
import unittest

from vps_browser_proxy import (
    HEADER,
    MSG_DATA,
    MSG_EOF,
    MSG_OPEN,
    MSG_OPEN_ERR,
    MSG_OPEN_OK,
    MSG_PING,
    MSG_PONG,
    MSG_RESET,
    ProxySession,
    is_allowed_ip,
    validate_target,
)


class _BufferWriter:
    def __init__(self, reader):
        self.reader = reader

    def write(self, data):
        self.reader.feed_data(data)

    async def drain(self):
        await asyncio.sleep(0)


class VPSBrowserProxyTests(unittest.IsolatedAsyncioTestCase):
    def test_ip_allowlist_blocks_loopback_private_and_metadata(self):
        self.assertFalse(is_allowed_ip("127.0.0.1"))
        self.assertFalse(is_allowed_ip("::1"))
        self.assertFalse(is_allowed_ip("169.254.169.254"))
        self.assertFalse(is_allowed_ip("10.0.0.1"))
        self.assertFalse(is_allowed_ip("192.168.1.5"))
        self.assertFalse(is_allowed_ip("::ffff:127.0.0.1"))
        self.assertTrue(is_allowed_ip("1.1.1.1"))
        self.assertTrue(is_allowed_ip("2606:4700:4700::1111"))
        self.assertTrue(is_allowed_ip("127.0.0.1", allow_private=True))

    def test_validate_target_rejects_bad_hosts_and_ports(self):
        self.assertIsNone(validate_target("", 443))
        self.assertIsNone(validate_target("bad host", 443))
        self.assertIsNone(validate_target("example.com", 0))
        self.assertIsNone(validate_target("example.com", 70000))
        self.assertIsNone(validate_target("example.com", "443"))
        self.assertEqual(validate_target("example.com", 443), ("example.com", 443))

    async def test_multiplexed_proxy_echo_and_blocked_loopback(self):
        # Local echo server on loopback
        async def handle_echo(reader, writer):
            try:
                while chunk := await reader.read(4096):
                    writer.write(b"ECHO:" + chunk)
                    await writer.drain()
            finally:
                writer.close()

        server = await asyncio.start_server(handle_echo, "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]

        async def read_frame(reader):
            hdr = await asyncio.wait_for(reader.readexactly(HEADER.size), timeout=3)
            mtype, sid, length = HEADER.unpack(hdr)
            body = await asyncio.wait_for(reader.readexactly(length), timeout=3) if length else b""
            return mtype, sid, body

        def pack(mtype, sid, body=b""):
            return HEADER.pack(mtype, sid, len(body)) + body

        try:
            # 1) Production mode blocks loopback targets
            c2s = asyncio.StreamReader()
            s2c = asyncio.StreamReader()
            session_blocked = ProxySession(c2s, _BufferWriter(s2c), allow_private=False)
            task = asyncio.create_task(session_blocked.run())
            c2s.feed_data(pack(MSG_PING, 0, b"hi"))
            self.assertEqual(await read_frame(s2c), (MSG_PONG, 0, b"hi"))
            c2s.feed_data(pack(MSG_OPEN, 1, json.dumps({"host": "127.0.0.1", "port": port}).encode()))
            mtype, sid, body = await read_frame(s2c)
            self.assertEqual((mtype, sid, body), (MSG_OPEN_ERR, 1, b"blocked"))
            c2s.feed_eof()
            await task

            # 2) Loopback-allowed test mode relays full-duplex TCP streams cleanly
            c2s = asyncio.StreamReader()
            s2c = asyncio.StreamReader()
            session = ProxySession(c2s, _BufferWriter(s2c), allow_private=True)
            task = asyncio.create_task(session.run())
            c2s.feed_data(pack(MSG_OPEN, 7, json.dumps({"host": "127.0.0.1", "port": port}).encode()))
            self.assertEqual(await read_frame(s2c), (MSG_OPEN_OK, 7, b""))
            c2s.feed_data(pack(MSG_DATA, 7, b"hello vps"))
            self.assertEqual(await read_frame(s2c), (MSG_DATA, 7, b"ECHO:hello vps"))
            c2s.feed_data(pack(MSG_EOF, 7))
            mtype, sid, _ = await read_frame(s2c)
            self.assertEqual((mtype, sid), (MSG_EOF, 7))
            c2s.feed_data(pack(MSG_RESET, 7))
            c2s.feed_eof()
            await task
        finally:
            server.close()
            await server.wait_closed()

    async def test_h2_011_remote_eof_closes_tcp_writer_cleanly_without_leaking_fd(self):
        from unittest.mock import patch
        import vps_browser_proxy

        async def handle_one_shot(_reader, writer):
            writer.write(b"bye")
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        server = await asyncio.start_server(handle_one_shot, "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        captured_writers = []
        orig_resolve = vps_browser_proxy.resolve_and_connect

        async def tracking_resolve(host, p, *, allow_private=False):
            conn, err = await orig_resolve(host, p, allow_private=allow_private)
            if conn is not None:
                captured_writers.append(conn[1])
            return conn, err

        async def read_frame(reader):
            hdr = await asyncio.wait_for(reader.readexactly(HEADER.size), timeout=3)
            mtype, sid, length = HEADER.unpack(hdr)
            body = await asyncio.wait_for(reader.readexactly(length), timeout=3) if length else b""
            return mtype, sid, body

        def pack(mtype, sid, body=b""):
            return HEADER.pack(mtype, sid, len(body)) + body

        try:
            with patch.object(vps_browser_proxy, "resolve_and_connect", side_effect=tracking_resolve):
                c2s = asyncio.StreamReader()
                s2c = asyncio.StreamReader()
                session = ProxySession(c2s, _BufferWriter(s2c), allow_private=True)
                task = asyncio.create_task(session.run())

                c2s.feed_data(pack(MSG_OPEN, 11, json.dumps({"host": "127.0.0.1", "port": port}).encode()))
                self.assertEqual(await read_frame(s2c), (MSG_OPEN_OK, 11, b""))
                self.assertEqual(await read_frame(s2c), (MSG_DATA, 11, b"bye"))
                self.assertEqual(await read_frame(s2c), (MSG_EOF, 11, b""))

                # Even WITHOUT client sending MSG_RESET, remote EOF must drop the stream AND close the TCP writer.
                for _ in range(50):
                    if 11 not in session.streams and captured_writers and captured_writers[0].is_closing():
                        break
                    await asyncio.sleep(0.01)

                self.assertEqual(len(captured_writers), 1)
                self.assertNotIn(11, session.streams)
                self.assertTrue(captured_writers[0].is_closing())

                # Verify MAX_STREAMS enforces exact capacity before spawning open_tasks (no off-by-one)
                with patch.object(vps_browser_proxy, "MAX_STREAMS", 1):
                    session.streams[99] = (None, None, None, None)
                    c2s.feed_data(pack(MSG_OPEN, 12, json.dumps({"host": "127.0.0.1", "port": port}).encode()))
                    self.assertEqual(await read_frame(s2c), (MSG_OPEN_ERR, 12, b"limit"))
                    session.streams.pop(99, None)

                c2s.feed_eof()
                await task
        finally:
            server.close()
            await server.wait_closed()


if __name__ == "__main__":
    unittest.main()

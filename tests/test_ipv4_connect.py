"""Offline fixtures for the loopback CONNECT endpoint."""

import asyncio
import importlib.util
from pathlib import Path
import socket
import unittest
from unittest.mock import AsyncMock, patch


spec = importlib.util.spec_from_file_location(
    "ipv4_connect", Path(__file__).resolve().parents[1] / "service" / "ipv4-connect.py"
)
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)


class Writer:
    def __init__(self):
        self.data = bytearray()
        self.closed = False

    def write(self, data):
        self.data.extend(data)

    async def drain(self):
        pass

    def write_eof(self):
        pass

    def close(self):
        self.closed = True


def reader(data):
    stream = asyncio.StreamReader()
    stream.feed_data(data)
    stream.feed_eof()
    return stream


class ConnectTests(unittest.IsolatedAsyncioTestCase):
    async def test_rejects_non_global_dns_destinations_before_connecting(self):
        loop = asyncio.get_running_loop()
        replies = [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", 443)),
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("192.0.2.2", 443)),
        ]
        with patch.object(loop, "getaddrinfo", AsyncMock(return_value=replies)), patch.object(
            asyncio, "open_connection", AsyncMock()
        ) as opened:
            with self.assertRaisesRegex(OSError, "No reachable public IPv4"):
                await relay.connect_ipv4("target.example.net", 443)
            opened.assert_not_awaited()

    async def test_valid_tunnel_relays_both_directions_and_closes(self):
        upstream, client = Writer(), Writer()
        open_fixture = AsyncMock(return_value=(reader(b"server data"), upstream))
        with patch.object(relay, "connect_ipv4", open_fixture):
            await relay.proxy(
                reader(b"CONNECT target.example.net:443 HTTP/1.1\r\n\r\nclient data"), client
            )
        open_fixture.assert_awaited_once_with("target.example.net", 443)
        self.assertEqual(upstream.data, b"client data")
        self.assertEqual(client.data, b"HTTP/1.1 200 Connection Established\r\n\r\nserver data")
        self.assertTrue(client.closed and upstream.closed)

    async def test_non_http_port_or_method_never_connects(self):
        for request in (b"CONNECT target.example.net:22 HTTP/1.1", b"GET / HTTP/1.1"):
            with self.subTest(request=request):
                client = Writer()
                with patch.object(relay, "connect_ipv4", AsyncMock()) as opened:
                    await relay.proxy(reader(request + b"\r\n\r\n"), client)
                    opened.assert_not_awaited()
                self.assertTrue(client.data.startswith(b"HTTP/1.1 502"))
                self.assertTrue(client.closed)


if __name__ == "__main__":
    unittest.main()

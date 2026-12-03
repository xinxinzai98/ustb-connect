"""Loopback-only IPv4 CONNECT endpoint for an administrator-configured SSH forward."""

import argparse
import asyncio
import ipaddress
import socket


async def copy_stream(reader, writer):
    while True:
        data = await reader.read(65536)
        if not data:
            writer.write_eof()
            return
        writer.write(data)
        await writer.drain()


async def connect_ipv4(host, port):
    loop = asyncio.get_running_loop()
    addresses = await loop.getaddrinfo(host, port, family=socket.AF_INET, type=socket.SOCK_STREAM)
    for _, _, _, _, (address, _) in addresses:
        ip = ipaddress.IPv4Address(address)
        if ip.is_global and not ip.is_multicast:
            try:
                return await asyncio.wait_for(asyncio.open_connection(address, port, family=socket.AF_INET), 5)
            except (OSError, asyncio.TimeoutError):
                continue
    raise OSError('No reachable public IPv4 target')


async def proxy(reader, writer):
    upstream = None
    try:
        header = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 5)
        method, authority, version = header.split(b'\r\n', 1)[0].decode('ascii').split()
        host, separator, port = authority.rpartition(':')
        if method != 'CONNECT' or version not in ('HTTP/1.0', 'HTTP/1.1') or not separator or not host or ':' in host or port not in ('80', '443'):
            raise ValueError('Unsupported CONNECT target')
        remote, upstream = await asyncio.wait_for(connect_ipv4(host, int(port)), 12)
        writer.write(b'HTTP/1.1 200 Connection Established\r\n\r\n')
        await writer.drain()
        await asyncio.gather(copy_stream(reader, upstream), copy_stream(remote, writer))
    except (OSError, ValueError, EOFError, asyncio.TimeoutError, asyncio.LimitOverrunError):
        if upstream is None:
            writer.write(b'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
    finally:
        writer.close()
        if upstream:
            upstream.close()


async def main(port):
    server = await asyncio.start_server(proxy, '127.0.0.1', port, limit=8192)
    async with server:
        await server.serve_forever()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--port', required=True, type=int)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error('port must be between 1 and 65535')
    asyncio.run(main(args.port))

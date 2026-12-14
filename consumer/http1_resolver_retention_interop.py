"""Exercise the 64-generation ceiling over real TCP, not a configuration counter."""
from contextlib import ExitStack
import select
import socket
import sys

from http_interop import application, expect_exit, parse_headers


def accept_generation(listener, stack, generation):
    connection = stack.enter_context(listener.accept()[0])
    connection.settimeout(10)
    wire = stack.enter_context(connection.makefile('rb'))
    request = wire.readline(256)
    assert request == f'GET /generation/{generation} HTTP/1.1\r\n'.encode('ascii'), (generation, request)
    assert parse_headers(wire).get_all('Host') == ['authority.example.test']
    body = f'generation-{generation}'.encode('ascii')
    connection.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n'.encode('ascii') + body)
    return wire


def exercise(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener, ExitStack() as stack:
        listener.settimeout(10)
        with application(binary, '--http1-resolver-retained', str(listener.getsockname()[1])) as child:
            held = [accept_generation(listener, stack, generation) for generation in range(1, 65)]
            assert held[0].read(1) == b'', 'oldest socket did not reach TCP terminal before successor'
            fresh = accept_generation(listener, stack, 65)
            for predecessor in held[1:]:
                assert predecessor.read(1) == b'', 'predecessor carried further traffic after returning its lease'
            assert fresh.read(1) == b'', 'successor carried an unrequested exchange'
            expect_exit(child, b'PASS http1 resolver retained ceiling')
        assert not select.select([listener], [], [], 0)[0], 'refused rotation or release dialed another socket'
    print('PASS exercise retained_ceiling: 64 held generations, atomic refusal, next generation after actual release')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_resolver_retention_interop.py <http_loopback>; assertions required')
    exercise(sys.argv[1])

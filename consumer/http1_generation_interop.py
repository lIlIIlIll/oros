"""HTTP/1.1 generation retirement against independent real TCP sockets."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from http.client import parse_headers
import select
import socket
import sys

from http_interop import application, expect_exit


def verify(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, '--http1-generation-interop', f'http://127.0.0.1:{port}', mode) as child:
            connection, _ = listener.accept()
            with connection, connection.makefile('rb') as wire:
                connection.settimeout(8)
                assert wire.readline(256) == b'GET /old HTTP/1.1\r\n'
                assert parse_headers(wire).get_all('Host') == [f'127.0.0.1:{port}']
                connection.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nold-data')
                try:
                    assert wire.read(1) == b'', 'the retiring socket carried a forbidden request'
                except ConnectionResetError:
                    assert mode == 'security', 'graceful drain reset its peer'
            expect_exit(child, f'PASS http1-generation-{mode}'.encode())
        assert not select.select([listener], [], [], 0)[0], 'the sealed generation opened another TCP socket'
    print(f'PASS http1 generation {mode}: one real connection, old body contract and actual TCP terminal')


def answer_once(listener, label):
    connection, _ = listener.accept()
    with connection, connection.makefile('rb') as wire:
        connection.settimeout(8)
        assert wire.readline(256) == f'GET /{label} HTTP/1.1\r\n'.encode()
        assert parse_headers(wire).get_all('Host') == ['authority.example.test']
        connection.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n' + label.encode() + b'-data')
        assert wire.read(1) == b'', 'a second HTTP request reused the retired leg'


def verify_resolver_replacement(binary, mode):
    argument = mode.removeprefix('width')
    with socket.create_server(('127.0.0.1', 0)) as old, socket.create_server(('127.0.0.1', 0)) as fresh:
        old.settimeout(8)
        fresh.settimeout(8)
        with ThreadPoolExecutor(2) as peers:
            first = peers.submit(answer_once, old, 'old')
            second = peers.submit(answer_once, fresh, 'new')
            with application(binary, '--http1-rotate-resolver', str(old.getsockname()[1]),
                             str(fresh.getsockname()[1]), argument) as child:
                expect_exit(child, f'PASS http1-rotate-resolver-{argument}'.encode())
            first.result(timeout=8)
            second.result(timeout=8)
        assert not select.select([old, fresh], [], [], 0)[0], 'rotation made an extra dial'
    print(f'PASS verify_resolver_replacement {mode}: distinct TCP destinations, exact requests, old charge returned')


def serve_route(listener, authority, paths, *, proxied):
    connection, _ = listener.accept()
    with connection, connection.makefile('rb') as wire:
        connection.settimeout(8)
        prefix = f'http://{authority}' if proxied else ''
        for path in paths:
            assert wire.readline(256) == f'GET {prefix}/{path} HTTP/1.1\r\n'.encode()
            headers = parse_headers(wire)
            assert headers.get_all('Host') == [authority] and headers.get('Proxy-Authorization') is None
            connection.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(path)}\r\n\r\n{path}'.encode())
        assert wire.read(1) == b'', 'rotation sent extra traffic on this peer'


def verify_proxy_replacement(binary):
    with ExitStack() as stack:
        listeners = [stack.enter_context(socket.create_server(('127.0.0.1', 0))) for _ in range(3)]
        for listener in listeners:
            listener.settimeout(8)
        old, fresh, bypass = listeners
        with ThreadPoolExecutor(3) as peers:
            jobs = [peers.submit(serve_route, old, 'authority.example.test', ['old'], proxied=True),
                    peers.submit(serve_route, fresh, 'authority.example.test', ['fresh'], proxied=True),
                    peers.submit(serve_route, bypass, 'bypass.example.test', ['before', 'after'], proxied=False)]
            ports = [str(listener.getsockname()[1]) for listener in listeners]
            with application(binary, '--http1-rotate-proxy-resolver', *ports) as child:
                expect_exit(child, b'PASS http1-rotate-proxy-resolver')
            for result in jobs:
                result.result(timeout=8)
        assert not select.select(listeners, [], [], 0)[0], 'one of the resolver legs dialed again'
    print('PASS verify_proxy_replacement isolated: the same NO_PROXY socket spans real proxy rotation')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_generation_interop.py <http_loopback executable>; assertions must be enabled')
    for selected in ('graceful', 'security'):
        verify(sys.argv[1], selected)
    for mode in ('width1', 'width2', 'timed', 'late'):
        verify_resolver_replacement(sys.argv[1], mode)
    verify_proxy_replacement(sys.argv[1])

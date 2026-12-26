"""Independently witness H1 DNS revocation, both leg directions, and transferred CONNECT."""
from contextlib import ExitStack
import select
import socket
import sys

from http_interop import application, expect_exit, parse_headers


def open_peer(listener, stack):
    conn = stack.enter_context(listener.accept()[0])
    conn.settimeout(7)
    return conn, stack.enter_context(conn.makefile('rb'))


def respond(pair, via_proxy, path, body):
    conn, wire = pair
    host = 'authority.example.test' if via_proxy else 'bypass.example.test'
    target = f'http://{host}{path}' if via_proxy else path
    actual = wire.readline(512)
    assert actual == f'GET {target} HTTP/1.1\r\n'.encode('ascii'), actual
    assert parse_headers(wire).get_all('Host') == [host]
    conn.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n'.encode('ascii') + body)


def require_terminal(pair, *, abort=False):
    try:
        assert pair[1].read(1) == b'', 'the terminal peer received unexpected traffic'
    except ConnectionResetError:
        if not abort:
            raise


def exercise(binary, side):
    via_proxy = side == 'proxy'
    with ExitStack() as stack:
        old, fresh, unaffected = [stack.enter_context(socket.create_server(('127.0.0.1', 0))) for _ in range(3)]
        for listener in (old, fresh, unaffected):
            listener.settimeout(7)
        ports = [str(listener.getsockname()[1]) for listener in (old, fresh, unaffected)]
        with application(binary, '--http1-resolver-security', *ports, side) as child:
            other = open_peer(unaffected, stack)
            respond(other, not via_proxy, '/before', b'before')
            prior = []
            for generation in range(1, 4):
                held = open_peer(old, stack)
                respond(held, via_proxy, f'/held/{generation}', b'held-body')
                prior.append(held)
            for held in prior:
                require_terminal(held, abort=True)
            respond(other, not via_proxy, '/after', b'after')  # The original other-leg socket.
            assert not select.select([unaffected, old], [], [], 0)[0], 'wrong-leg retirement or late old dial'
            for generation, body in ((4, b'four'), (5, b'five')):
                new = open_peer(fresh, stack)
                respond(new, via_proxy, f'/successor/{generation}', body)
                require_terminal(new, abort=generation == 4)
            require_terminal(other, abort=True)
            expect_exit(child, b'PASS http1 resolver selective security')
        assert not select.select([old, fresh, unaffected], [], [], 0)[0], 'unexpected DNS follow-up connection'
    print(f'PASS exercise {side}: three old terminals, no late DNS dial, two successors, same opposite socket')


def transfer(binary):
    with ExitStack() as stack:
        listener = stack.enter_context(socket.create_server(('127.0.0.1', 0)))
        listener.settimeout(7)
        with application(binary, '--http1-resolver-transferred', str(listener.getsockname()[1])) as child:
            conn, wire = open_peer(listener, stack)
            assert wire.readline(512) == b'CONNECT authority.example.test:80 HTTP/1.1\r\n'
            head = parse_headers(wire)
            assert head.get_all('Host') == ['authority.example.test:80']
            conn.sendall(b'HTTP/1.1 200 Connection established\r\n\r\n')
            assert wire.read(5) == b'owner'
            conn.sendall(b'owner')
            require_terminal((conn, wire))
            expect_exit(child, b'PASS http1 resolver transferred CONNECT')
        assert not select.select([listener], [], [], 0)[0], 'the transferred owner introduced a second socket'
    print('PASS transfer transferred_dns: the actual CONNECT survives both rotations and client close')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_resolver_security_interop.py <http_loopback>; assertions required')
    for which in ('origin', 'proxy'):
        exercise(sys.argv[1], which)
    transfer(sys.argv[1])

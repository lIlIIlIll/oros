"""Freeze the client clock around two resolver callbacks and witness actual HTTP submissions."""
from http.client import parse_headers
import select
import socket
import sys

from http_interop import application, expect_exit


def visit_origin(listener, port, mode):
    peer, _ = listener.accept()
    with peer, peer.makefile('rb') as wire:
        peer.settimeout(8)
        path = b'/start' if mode == 'redirect-expiry' else b'/ready'
        assert wire.readline(128) == b'GET ' + path + b' HTTP/1.1\r\n'
        headers = parse_headers(wire)
        assert headers.get_all('Host') == [f'budget.example.test:{port}']
        if mode == 'redirect-expiry':
            peer.sendall(b'HTTP/1.1 302 Found\r\nLocation: /too-late\r\n'
                         b'Content-Length: 3\r\nConnection: close\r\n\r\nold')
        else:
            peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok')
        assert wire.read(1) == b'', 'original HTTP stream did not retire'


def exercise_retry_budget(binary, mode):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, '--http1-retry-budget', str(port), mode) as child:
            if mode != 'retry-expiry':
                visit_origin(listener, port, mode)
            expect_exit(child, f'PASS http1-retry-budget-{mode}'.encode())
        assert not select.select([listener], [], [], 0)[0], 'unexpected HTTP submission at or after the budget'
    print(f'PASS exercise_retry_budget {mode}: same absolute deadline on both lookups, exact origin submissions')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_retry_budget_interop.py <http_loopback executable>; assertions required')
    for mode in ('retry-expiry', 'redirect-expiry', 'retry-success'):
        exercise_retry_budget(sys.argv[1], mode)

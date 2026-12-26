"""Independent TCP peer for generic HTTP/1.1 Upgrade, without WebSocket or TLS."""

from http.client import parse_headers
import select
import socket
import sys

from http_interop import application, expect_exit


SWITCH = b'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: DemO/3\r\n\r\n'


def read_offer(wire, port):
    assert wire.readline() == b'GET /upgrade?q=1 HTTP/1.1\r\n'
    head = parse_headers(wire)
    assert head.get_all('Host') == [f'127.0.0.1:{port}']
    assert head.get_all('Upgrade') == ['demo/2, demo/3', 'other']
    connection = ','.join(head.get_all('Connection', [])).lower().split(',')
    assert 'upgrade' in tuple(token.strip() for token in connection)
    assert head.get('Transfer-Encoding') is None and head.get('Content-Length') in (None, '0')


def serve(listener, port):
    for outcome in ('switch', 'refusal', 'unoffered', 'idle'):
        peer, _ = listener.accept()
        with peer, peer.makefile('rb') as wire:
            peer.settimeout(7)
            read_offer(wire, port)
            if outcome == 'switch':
                peer.sendall(b'HTTP/1.1 103 Early Hints\r\n\r\n' + SWITCH + b'\0\xffabc')
                assert wire.read(5) == b'hello'
                peer.sendall(b'following')
                peer.shutdown(socket.SHUT_WR)
            elif outcome == 'refusal':
                peer.sendall(b'HTTP/1.1 426 Upgrade Required\r\nContent-Length: 6\r\n\r\ndenied')
            elif outcome == 'unoffered':
                peer.sendall(SWITCH.replace(b'DemO/3', b'Demo/4'))
            else:
                peer.sendall(SWITCH)
            assert wire.read(1) == b'', f'{outcome}: client did not retire its actual TCP connection'


def plain_request(wire, path):
    assert wire.readline(256) == b'GET ' + path + b' HTTP/1.1\r\n'
    assert parse_headers(wire).get('Upgrade') is None


def serve_transferred_pool(listener, port):
    first, _ = listener.accept()
    with first, first.makefile('rb') as wire:
        first.settimeout(8)
        plain_request(wire, b'/warm')
        first.sendall(b'HTTP/1.1 204 No Content\r\n\r\n')
        read_offer(wire, port)
        first.sendall(b'HTTP/1.1 103 Early Hints\r\n\r\n' + SWITCH + b'\0\xffabc')
        assert wire.read(6) == b'queued', 'the successor did not reach the queued-credit boundary'
        assert not select.select([listener], [], [], 0)[0], 'transferred credit allowed a premature second TCP dial'
        first.sendall(b'release')
        assert wire.read(1) == b'', 'the original physical endpoint did not retire'

    successor, _ = listener.accept()
    with successor, successor.makefile('rb') as wire:
        successor.settimeout(8)
        plain_request(wire, b'/after-release')
        successor.sendall(b'HTTP/1.1 204 No Content\r\n\r\n')
        read_offer(wire, port)
        successor.sendall(b'HTTP/1.1 426 Upgrade Required\r\nContent-Length: 6\r\n\r\ndenied')
        assert wire.read(1) == b'', 'readable refusal recycled its switched candidate'

    final, _ = listener.accept()
    with final, final.makefile('rb') as wire:
        final.settimeout(8)
        read_offer(wire, port)
        final.sendall(b'HTTP/1.1 103 Early Hints\r\n\r\n' + SWITCH + b'\0\xffabc')
        assert wire.read(5) == b'owner', 'client close blocked or revoked the exported owner'
        final.sendall(b'live')
        final.shutdown(socket.SHUT_WR)
        assert wire.read(1) == b'', 'the exported owner did not close its physical transport'


def verify_pooled(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, '--http1-pooled-upgrade-interop', f'http://127.0.0.1:{port}') as child:
            serve_transferred_pool(listener, port)
            expect_exit(child, b'PASS http1-pooled-upgrade-interop')
        assert not select.select([listener], [], [], 0)[0], 'an unowned successor dial escaped the test'
    print('PASS http1 pooled generic 101: warm reuse, queued one-slot successor, physical retirement, '
          'readable non-reused refusal, transferred ownership survives security replacement and client close')

def main(binary):
    with socket.create_server(('127.0.0.1', 0)) as listener:
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, '--http1-upgrade-interop', f'http://127.0.0.1:{port}/upgrade?q=1') as child:
            serve(listener, port)
            expect_exit(child, b'PASS http1-upgrade-interop')
    print('PASS http1 generic 101: 103 then switch, exact read-alias prefetch, live data, readable 426, unoffered refusal, idle after handoff and four TCP retirements')
    verify_pooled(binary)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http_upgrade_interop.py <http_loopback executable>; assertions must be enabled')
    main(sys.argv[1])

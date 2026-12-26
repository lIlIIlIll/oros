"""Verify explicit HTTP/1 retry against a real refused and a real accepting TCP endpoint."""
from http.client import parse_headers
import select
import socket
import struct
import sys

from dns_interop import answer, response
from http_interop import application, expect_exit

LOOP = '127.0.0.1'


def read_retry_head(wire, method, authority='attempt.example.test'):
    assert wire.readline(128) == method + b' /retry HTTP/1.1\r\n'
    headers = parse_headers(wire)
    assert headers.get_all('Host') == [authority]
    return headers


def reset_on_close(peer):
    peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))


def accept_request(listener, mode, child):
    method = b'PUT' if mode.startswith('expect-') else b'POST' if mode == 'explicit' else b'GET'
    if mode == 'expect-reset':
        first, _ = listener.accept()
        with first, first.makefile('rb') as wire:
            first.settimeout(8)
            assert read_retry_head(wire, method).get_all('Expect') == ['100-continue']
            assert not select.select([first], [], [], 0)[0], 'upload started before 100 Continue'
            reset_on_close(first)
    peer, _ = listener.accept()
    with peer, peer.makefile('rb') as wire:
        peer.settimeout(8)
        headers = read_retry_head(wire, method)
        if mode.startswith('expect-'):
            assert headers.get_all('Expect') == ['100-continue']
            if mode == 'expect-final':
                peer.sendall(b'HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\n\r\n')
                assert wire.read(1) == b'', 'upload started after an early final response'
                return
            peer.sendall(b'HTTP/1.1 100 Continue\r\n\r\n')
        if method in (b'POST', b'PUT'):
            assert headers.get_all('Content-Length') == ['5']
            assert wire.read(5) == b'value'
        if mode == 'delivered-reset':
            peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n')
            assert select.select([child.stdout], [], [], 8)[0], 'no response-handoff witness'
            assert child.stdout.readline() == b'HEAD DELIVERED\n'
            reset_on_close(peer)
            return
        if mode == 'delivered':
            peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhi')
            peer.shutdown(socket.SHUT_WR)
        else:
            peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone')
        assert wire.read(1) == b'', 'connection reused the peer for an extra attempt'


def exercise_retry(binary, mode):
    # Reserve a local port without listening: the first dial receives real ECONNREFUSED.
    with socket.socket() as refused, socket.create_server((LOOP, 0)) as listener:
        refused.bind((LOOP, 0))
        listener.settimeout(8)
        is_live = mode in ('get', 'explicit') or mode.startswith(('delivered', 'expect-'))
        with application(binary, '--http1-retry', str(refused.getsockname()[1]),
                         str(listener.getsockname()[1]), mode) as child:
            if is_live:
                accept_request(listener, mode, child)
            expect_exit(child, f'PASS http1-retry-{mode}'.encode())
        assert not select.select([listener], [], [], 0)[0], 'retry attempted an unexpected connection'
    print(f'PASS exercise_retry {mode}: exact attempts and unchanged deadline')


def exchange_dns(udp, listener, mode):
    count = 2 if mode == 'dns-explicit' else 1
    families = (1,) if mode == 'dns-nxdomain' else (1, 28)
    for attempt in range(count):
        for family in families:
            query, sender = udp.recvfrom(512)
            assert query[4:12] == struct.pack('!4H', 1, 0, 0, 0)
            assert query[12:] == b'\x07attempt\x07example\x04test\x00' + struct.pack('!HH', family, 1)
            assert not select.select([listener], [], [], 0)[0], 'HTTP dial preceded the completed DNS attempt'
            if mode == 'dns-nxdomain':
                reply = response(query, 0x8183)
            elif attempt == 0:
                reply = response(query, 0x8182)
            elif family == 1:
                reply = answer(query, family, 30, LOOP)
            else:
                reply = response(query, 0x8180)
            udp.sendto(reply, sender)


def exercise_dns_retry(binary, mode):
    with socket.socket(type=socket.SOCK_DGRAM) as dns, socket.create_server((LOOP, 0)) as listener:
        dns.bind((LOOP, 0))
        dns.settimeout(8)
        listener.settimeout(8)
        port = listener.getsockname()[1]
        with application(binary, '--http1-retry', str(dns.getsockname()[1]), str(port), mode) as child:
            exchange_dns(dns, listener, mode)
            if mode == 'dns-explicit':
                peer, _ = listener.accept()
                with peer, peer.makefile('rb') as wire:
                    peer.settimeout(8)
                    assert read_retry_head(wire, b'POST', f'attempt.example.test:{port}').get_all('Content-Length') == ['5']
                    assert wire.read(5) == b'value'
                    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone')
                    assert wire.read(1) == b''
            expect_exit(child, f'PASS http1-retry-{mode}'.encode())
        assert not select.select([dns, listener], [], [], 0)[0], 'unexpected additional DNS or HTTP attempt'
    print(f'PASS exercise_dns_retry {mode}: DNS response classes, exact attempts and one safe origin submission')

if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 http1_retry_interop.py <http_loopback executable>; assertions required')
    for selected in ('get', 'explicit', 'post', 'one-shot', 'disabled', 'limit', 'exhausted',
                     'delivered', 'delivered-reset', 'expect-reset', 'expect-final'):
        exercise_retry(sys.argv[1], selected)
    for selected in ('dns-explicit', 'dns-disabled', 'dns-one-shot', 'dns-nxdomain'):
        exercise_dns_retry(sys.argv[1], selected)

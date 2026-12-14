"""Witness optional retry over one authenticated physical slot and a fixed HTTPS origin."""
from http.client import parse_headers
from pathlib import Path
import select
import socket
import ssl
import subprocess
import sys
import tempfile

from h2.events import ConnectionTerminated, RequestReceived, StreamReset
from hyperframe.frame import GoAwayFrame

from adaptive_pool_interop import http1, http2, listener
from h2_retry_interop import Peer
from http_interop import application, expect_exit
from tls_native_interop import HOST, LOOP, material


def make_context(work, version, protocol, *, reject=False):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = version
    context.load_cert_chain(work / ('rejected.pem' if reject else 'server.pem'), work / 'server.key')
    if protocol is not None:
        context.set_alpn_protocols([protocol])
    return context


def read_first_h2(peer, authority, *, expire=False):
    def check(fields):
        assert (fields[':method'], fields[':scheme'], fields[':authority'], fields['content-length']) == (
            'POST', 'https', authority, '3')
    old = Peer(peer)
    assert old.until_end({1: '/binary'}, check_head=check) == (1, b'abc')
    if expire:
        await_timed_out_stream(old)
        return
    peer.sendall(GoAwayFrame(0, last_stream_id=0, error_code=0).serialize())
    old.await_disconnect()
    peer.unwrap().close()


def await_timed_out_stream(peer):
    reset, drains = [], []
    while packet := peer.tcp.recv(16384):
        for event in peer.wire.receive_data(packet):
            assert not isinstance(event, RequestReceived), 'header timeout retried on the original TCP connection'
            if isinstance(event, StreamReset):
                reset.append((event.stream_id, event.error_code))
            elif isinstance(event, ConnectionTerminated):
                drains.append((event.last_stream_id, event.error_code))
    assert reset == [(1, 8)] and drains == [(0, 0)], (reset, drains)
    peer.tcp.unwrap().close()


def wait_first_h1(peer, authority):
    with peer.makefile('rb') as wire:
        assert wire.readline(128) == b'POST /binary HTTP/1.1\r\n'
        fields = parse_headers(wire)
        assert fields.get_all('Host') == [authority] and fields.get_all('Content-Length') == ['3']
        assert wire.read(3) == b'abc'
        try:
            assert wire.read(1) == b'', 'timed-out connection sent a replacement request'
        except (ssl.SSLEOFError, ConnectionResetError):
            pass  # A failed H1 exchange owns abort, not graceful TLS close.


def exchange_first(server, work, version, mode, authority):
    protocol = 'http/1.1' if mode == 'from-h1' else 'h2'
    context = make_context(work, version, protocol)
    raw, _ = server.accept()
    with raw:
        raw.settimeout(8)
        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert peer.selected_alpn_protocol() == protocol
            if protocol == 'h2':
                read_first_h2(peer, authority, expire=mode == 'head-timeout')
            else:
                wait_first_h1(peer, authority)


def exchange_successor(server, work, version, mode, authority):
    reject = mode == 'reject'
    protocol = 'h2' if mode in ('h2', 'from-h1', 'reject') else 'http/1.1' if mode == 'http/1.1' else None
    context = make_context(work, version, protocol, reject=reject)
    raw, _ = server.accept()
    with raw:
        raw.settimeout(8)
        try:
            with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
                assert not reject, 'untrusted replacement completed TLS'
                assert peer.selected_alpn_protocol() == protocol
                (http2 if protocol == 'h2' else http1)(peer, authority, b'abc')
                peer.unwrap().close()
        except ssl.SSLError as error:
            assert reject and (isinstance(error, ssl.SSLEOFError) or error.reason == 'TLSV1_ALERT_UNKNOWN_CA'), error


def exercise(binary, work, version, mode):
    with listener() as server:
        authority = f'{HOST}:{server.getsockname()[1]}'
        with application(binary, f'https://{authority}/binary', str(work / 'root.der'), str(work / 'hosts'),
                         'pool-retry', mode) as child:
            exchange_first(server, work, version, mode, authority)
            if mode not in ('disabled', 'one-shot', 'head-timeout'):
                exchange_successor(server, work, version, mode, authority)
            expect_exit(child, f'PASS adaptive retry {mode}'.encode())
        assert not select.select([server], [], [], 0)[0], 'unexpected retry or plaintext fallback dial'
    print(f'PASS exercise_adaptive_retry {version.name} {mode}: exact authentication, body open and dial counts')

def exchange_with_idle_http1(server, work, version, authority, child):
    h1_context = make_context(work, version, 'http/1.1')
    h2_context = make_context(work, version, 'h2')
    first, _ = server.accept()
    first.settimeout(8)
    with first, h1_context.wrap_socket(first, server_side=True, suppress_ragged_eofs=False) as http:
        with http.makefile('rb') as wire:
            assert http.selected_alpn_protocol() == 'http/1.1'
            assert wire.readline(128) == b'GET /original?old=1 HTTP/1.1\r\n'
            assert parse_headers(wire).get_all('Host') == [authority]
            http.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n')
            second, _ = server.accept()
            second.settimeout(8)
            with second, h2_context.wrap_socket(second, server_side=True, suppress_ragged_eofs=False) as multiplexed:
                assert multiplexed.selected_alpn_protocol() == 'h2'
                old = Peer(multiplexed)
                assert old.until_end({1: '/binary?new=1'}) == (1, b'abc')
                http.sendall(b'!')
                assert select.select([child.stdout], [], [], 8)[0], 'H1 did not become idle before GOAWAY'
                assert child.stdout.readline() == b'IDLE H1\n'
                multiplexed.sendall(GoAwayFrame(0, last_stream_id=0, error_code=0).serialize())
                reply_on_reused_http1(http, wire, authority)
                old.await_disconnect()
                multiplexed.unwrap().close()


def reply_on_reused_http1(peer, wire, authority):
    assert wire.readline(128) == b'POST /binary?new=1 HTTP/1.1\r\n', 'replay rewrote the request target'
    fields = parse_headers(wire)
    assert fields.get_all('Host') == [authority] and fields.get_all('Content-Length') == ['3']
    assert wire.read(3) == b'abc'
    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 32\r\n\r\n' + b'\xa5' * 32)
    peer.unwrap().close()


def exercise_reused_target(binary, work, version):
    with listener() as server:
        authority = f'{HOST}:{server.getsockname()[1]}'
        with application(binary, f'https://{authority}/binary?new=1', str(work / 'root.der'),
                         str(work / 'hosts'), 'pool-retry', 'idle-h1') as child:
            exchange_with_idle_http1(server, work, version, authority, child)
            expect_exit(child, b'PASS adaptive retry idle-h1')
        assert not select.select([server], [], [], 0)[0], 'retry dialed instead of reusing the live H1 slot'
    print(f'PASS exercise_adaptive_retry {version.name} idle-h1: same TCP, exact method, path, query and upload')


def main(binary):
    with tempfile.TemporaryDirectory(prefix='oros-adaptive-replay-') as directory:
        work = Path(directory)
        material(work)
        subprocess.run(['openssl', 'x509', '-req', '-in', 'server.csr', '-CA', 'untrusted.pem', '-CAkey',
                        'untrusted.key', '-set_serial', '3', '-days', '1', '-extfile', 'extensions', '-out', 'rejected.pem'],
                       cwd=work, stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=10)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n', encoding='ascii')
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            for mode in ('h2', 'http/1.1', 'absent', 'from-h1', 'reject', 'disabled', 'one-shot', 'head-timeout'):
                exercise(binary, work, version, mode)
            exercise_reused_target(binary, work, version)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 adaptive_retry_interop.py <tls_alpn_loopback executable>; assertions required')
    main(sys.argv[1])

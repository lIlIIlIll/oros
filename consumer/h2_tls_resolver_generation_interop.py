"""The strict H2 pool retires one TLS leg before replacing it, even across a stopped close waiter."""
from contextlib import ExitStack
from pathlib import Path
import select
import socket
import ssl
import subprocess
import sys
import tempfile

from h2_resolver_generation_interop import drain_frames
from h2_retry_interop import Peer
from http_interop import application, expect_exit
from tls_native_interop import HOST, LOOP, material


def secure(raw, work, version):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = version
    context.load_cert_chain(work / 'server.pem', work / 'server.key')
    context.set_alpn_protocols(['h2'])
    names = []
    context.set_servername_callback(lambda _socket, name, _context: names.append(name))
    raw.settimeout(8)
    peer = context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
    assert names == [HOST] and peer.selected_alpn_protocol() == 'h2' and peer.version() == (
        'TLSv1.3' if version == ssl.TLSVersion.TLSv1_3 else 'TLSv1.2')
    return peer


def check_head(fields):
    assert fields[':authority'] == HOST and fields[':scheme'] == 'https', fields


def original_exchange(peer, next_listener):
    old = Peer(peer)
    assert old.until_end({1: '/old'}, check_head=check_head) == (1, b'')
    old.wire.send_headers(1, [(':status', '200'), ('content-length', '1')])
    old.flush()
    draining = drain_frames(old)
    next(draining)
    assert not select.select([next_listener], [], [], 0)[0], 'replacement bypassed an admitted TLS connection'
    old.wire.send_data(1, b'a', end_stream=True)
    old.flush()
    assert list(draining) == [], 'original strict TLS generation emitted a duplicate GOAWAY'


def exercise(binary, work, mode):
    with ExitStack() as stack:
        old, replacement = [stack.enter_context(socket.create_server((LOOP, 0))) for _ in range(2)]
        for listener in (old, replacement):
            listener.settimeout(8)
        with application(binary, '--h2-opening', f'https://{HOST}', str(old.getsockname()[1]),
                         str(replacement.getsockname()[1]), str(work / 'root.der'), f'resolver-{mode}',
                         stdin=subprocess.PIPE) as child:
            with old.accept()[0] as raw, raw.dup() as watch:
                version = ssl.TLSVersion.TLSv1_3 if mode == 'close' else ssl.TLSVersion.TLSv1_2
                with secure(raw, work, version) as peer:
                    original_exchange(peer, replacement)
                    if mode == 'close':
                        # Acknowledge receipt of the client's alert without sending our own.
                        child.stdin.write(b'1\n')
                        child.stdin.flush()
                        assert select.select([child.stdout], [], [], 8)[0], 'stopped observer did not return'
                        assert child.stdout.readline() == b'TLS DNS OBSERVER STOPPED\n'
                        assert not select.select([watch], [], [], 0)[0], 'cancelling the observer stopped real TCP'
                        child.stdin.write(b'2\n')
                        child.stdin.close()
                        child.stdin = None
                        watch.settimeout(8)
                        try:
                            assert not watch.recv(1), 'data after the close-notify fence'
                        except ConnectionResetError:
                            pass  # Administrative abort may close either way.
                    else:
                        peer.unwrap().close()
            if mode == 'normal':
                with replacement.accept()[0] as raw, secure(raw, work, ssl.TLSVersion.TLSv1_3) as peer:
                    fresh = Peer(peer)
                    assert fresh.until_end({1: '/new'}, check_head=check_head) == (1, b'')
                    fresh.respond(1, b'b')
                    assert len(list(drain_frames(fresh))) == 1
                    peer.unwrap().close()
            expect_exit(child, f'PASS strict TLS resolver {mode}'.encode('ascii'))
        assert not select.select([old, replacement], [], [], 0)[0], 'unrequested strict TLS dial'
    print(f'PASS exercise strict_resolver_{mode}: original authority, ALPN and actual TLS/TCP terminal')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 h2_tls_resolver_generation_interop.py <https_loopback>; assertions required')
    with tempfile.TemporaryDirectory(prefix='oros-h2-tls-resolver-') as directory:
        work = Path(directory)
        material(work)
        for case in ('normal', 'close'):
            exercise(sys.argv[1], work, case)

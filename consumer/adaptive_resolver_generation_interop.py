"""Independent TLS peer validates two DNS leg changes in one adaptive pool."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
from threading import Event
import select
import socket
import ssl
import sys
import tempfile

from h2_resolver_generation_interop import drain_frames
from h2_retry_interop import Peer
from http_interop import application, expect_exit
from tls_native_interop import HOST, LOOP, material


TUNNEL = f'{HOST}:9443'


def head(peer):
    received = bytearray()
    while not received.endswith(b'\r\n\r\n'):
        byte = peer.recv(1)
        assert byte and len(received) < 4096, 'truncated or oversized request head'
        received += byte
    line, *headers = received[:-4].split(b'\r\n')
    return line.decode('ascii'), dict(tuple(part.strip().decode('ascii') for part in field.split(b':', 1))
                                       for field in headers)


def allow_connect(raw):
    line, fields = head(raw)
    headers = {name.lower(): value for name, value in fields.items()}
    assert line == f'CONNECT {TUNNEL} HTTP/1.1', line
    assert headers.get('host') == TUNNEL, headers
    assert 'proxy-authorization' not in headers, 'this witness requires a reusable CONNECT route'
    raw.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')


def h1_exchange(peer, path, authority, body):
    line, fields = head(peer)
    headers = {name.lower(): value for name, value in fields.items()}
    assert line == f'GET {path} HTTP/1.1', line
    assert headers.get('host') == authority and 'proxy-authorization' not in headers, headers
    peer.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n'.encode('ascii') + body)
    assert not peer.recv(1), 'first H1 connection was reused after its DNS leg changed'


def h2_authority(authority):
    def check(fields):
        assert fields[':authority'] == authority and fields[':scheme'] == 'https', fields
        assert 'proxy-authorization' not in fields, fields
    return check


def h2_exchanges(peer, proxy):
    h2 = Peer(peer)
    check = h2_authority(TUNNEL if proxy else HOST)
    assert h2.until_end({1: '/old' if proxy else '/new'}, check_head=check) == (1, b'')
    h2.respond(1, b'proxy-first' if proxy else b'direct-new')
    assert h2.until_end({3: '/kept'}, check_head=check) == (3, b'')
    if proxy:
        payload = b'proxy-reused'
        h2.wire.send_headers(3, [(':status', '200'), ('content-length', str(len(payload)))])
        h2.flush()
        sent = drain_frames(h2)
        next(sent)
        h2.wire.send_data(3, payload, end_stream=True)
        h2.flush()
        assert list(sent) == [], 'proxy DNS generation emitted a duplicate GOAWAY'
    else:
        h2.respond(3, b'direct-reused')
        assert len(list(drain_frames(h2))) == 1, 'direct H2 did not send one graceful GOAWAY'


def serve(listener, work, label, *, prerequisite=None, closed=None):
    proxy = label.startswith('proxy')
    protocol = 'h2' if label in ('proxy-old', 'direct-new') else 'http/1.1'
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(work / 'server.pem', work / 'server.key')
    context.set_alpn_protocols([protocol])
    names = []
    context.set_servername_callback(lambda _socket, name, _ctx: names.append(name))
    with listener.accept()[0] as raw:
        assert prerequisite is None or prerequisite.is_set(), 'replacement dial preceded the old TLS terminal'
        raw.settimeout(8)
        if proxy:
            allow_connect(raw)
        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert names == [HOST] and peer.selected_alpn_protocol() == protocol, (names, protocol)
            if protocol == 'h2':
                h2_exchanges(peer, proxy)
            else:
                h1_exchange(peer, '/new' if proxy else '/old', TUNNEL if proxy else HOST, label.encode('ascii'))
            if closed is not None:
                closed.set()
            peer.unwrap().close()


def exercise(binary, work):
    with ExitStack() as stack:
        listeners = [stack.enter_context(socket.create_server((LOOP, 0))) for _ in range(4)]
        for listener in listeners:
            listener.settimeout(12)
        direct, proxied = Event(), Event()
        threads = stack.enter_context(ThreadPoolExecutor(max_workers=4))
        peers = [threads.submit(serve, listeners[0], work, 'direct-old', closed=direct),
                 threads.submit(serve, listeners[1], work, 'direct-new', prerequisite=direct),
                 threads.submit(serve, listeners[2], work, 'proxy-old', closed=proxied),
                 threads.submit(serve, listeners[3], work, 'proxy-new', prerequisite=proxied)]
        ports = [str(listener.getsockname()[1]) for listener in listeners]
        with application(binary, '--resolver-generation', str(work / 'root.der'), *ports) as child:
            for peer in peers:
                peer.result(timeout=22)
            expect_exit(child, b'PASS adaptive resolver generation')
        assert not select.select(listeners, [], [], 0)[0], 'unexpected fallback, replay, or repeated DNS-leg socket'
    print('PASS exercise adaptive resolver generation: four TLS peers, CONNECT and SNI stable, both unaffected legs reused')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('Usage: python3 adaptive_resolver_generation_interop.py <tls_alpn_loopback>; assertions required')
    with tempfile.TemporaryDirectory(prefix='oros-adaptive-resolver-') as directory:
        work = Path(directory)
        material(work)
        exercise(sys.argv[1], work)

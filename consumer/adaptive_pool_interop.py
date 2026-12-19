#!/usr/bin/env python3
"""Use Python TLS/HTTP1 and hyper-h2 to witness a single adaptive pool slot."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, DataReceived, RequestReceived, StreamEnded
from tls_native_interop import HOST, LOOP, material

BODY = b'\xa5' * 32


def http1(peer, authority, expected):
    request = bytearray()
    while b'\r\n\r\n' not in request:
        data = peer.recv(2048)
        assert data and len(request) < 8192
        request += data
    headers, body = request.split(b'\r\n\r\n', 1)
    head, *fields = headers.lower().split(b'\r\n')
    assert head == b'post /binary http/1.1' and b'host: ' + authority.encode() in fields
    assert b'content-length: 3' in fields
    while len(body) < 3:
        data = peer.recv(3 - len(body))
        assert data
        body += data
    assert body == expected, body
    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 32\r\n\r\n' + BODY)


def http2(peer, authority, expected):
    conn = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    conn.initiate_connection()
    peer.sendall(conn.data_to_send())
    body = bytearray()
    answered = False
    while True:
        data = peer.recv(16384)
        assert data, 'EOF before orderly HTTP/2 GOAWAY'
        for event in conn.receive_data(data):
            if isinstance(event, RequestReceived):
                assert event.stream_id == 1 and not answered
                fields = dict(event.headers)
                assert (fields[':method'], fields[':authority'], fields[':path'], fields['content-length']) == (
                    'POST', authority, '/binary', '3')
            elif isinstance(event, DataReceived):
                assert event.stream_id == 1 and len(body) <= 3
                body += event.data
                conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
            elif isinstance(event, StreamEnded):
                assert event.stream_id == 1 and not answered and body == expected, body
                conn.send_headers(1, [(':status', '200'), ('content-length', '32')])
                conn.send_data(1, BODY, end_stream=True)
                answered = True
            elif isinstance(event, ConnectionTerminated):
                assert answered and event.error_code == 0
                return
        peer.sendall(conn.data_to_send())


def listener():
    server = socket.socket()
    server.bind((LOOP, 0))
    server.listen(4)
    server.settimeout(12)
    return server


def serve(server, work, name, payload, permit, retired):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(work / 'server.pem', work / 'server.key')
    context.set_alpn_protocols([name])
    authority = f'{HOST}:{server.getsockname()[1]}'
    raw, _ = server.accept()
    with raw:
        raw.settimeout(12)
        assert permit.is_set(), 'dial preceded predecessor protocol retirement'
        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert peer.selected_alpn_protocol() == name
            (http2 if name == 'h2' else http1)(peer, authority, payload)
            # Close-notify from this peer unlocks the client's physical retirement.
            retired.set()
            peer.unwrap().close()


def one_order(binary, work, first, second, mode):
    permit = threading.Event()
    permit.set()
    first_retired = threading.Event()
    second_retired = threading.Event()
    with listener() as a, listener() as b, ThreadPoolExecutor(max_workers=2) as threads:
        x = threads.submit(serve, a, work, first, b'abc', permit, first_retired)
        y = threads.submit(serve, b, work, second, b'def', first_retired, second_retired)
        url = lambda sock: f'https://{HOST}:{sock.getsockname()[1]}/binary'
        result = subprocess.run([binary, url(a), str(work / 'root.der'), str(work / 'hosts'),
                                 mode, first, url(b)], capture_output=True, timeout=25)
        assert result.returncode == 0, (result.stdout, result.stderr[-2000:])
        x.result()
        y.result()
        for server in (a, b):
            server.setblocking(False)
            try:
                duplicate, _ = server.accept()
            except BlockingIOError:
                continue
            duplicate.close()
            raise AssertionError('unexpected fallback, replay, or second dial')
    assert b'PASS adaptive TCP slot=1 cross-protocol=true no-replay=true payloads=abc/def' in result.stdout
    if mode == 'request-cross':
        assert result.stdout.splitlines().count(b'PASS adaptive request budget=1 attempts=2 bodies=2 rejected=1') == 1
        print(f'PASS logical {first}->{second} requests=3 attempts=2 bodies=2 rejected=1', flush=True)
    else:
        print(f'PASS adaptive {first}->{second} physical-slots=1 close-notify=both upload=abc/def', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary')
    binary = parser.parse_args().binary
    with tempfile.TemporaryDirectory(prefix='oros-adaptive-pool-') as directory:
        work = Path(directory)
        material(work)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n', encoding='ascii')
        for mode in ('pool-cross', 'request-cross'):
            one_order(binary, work, 'http/1.1', 'h2', mode)
            one_order(binary, work, 'h2', 'http/1.1', mode)


if __name__ == '__main__':
    main()

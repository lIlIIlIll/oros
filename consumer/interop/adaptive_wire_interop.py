"""One authority, two ALPN outcomes; count the connections and keep both alive."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import socket
import ssl
import subprocess
import sys
import tempfile

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import ConnectionTerminated, RequestReceived, StreamEnded
from tls_native_interop import HOST, LOOP, material


def http1(peer, authority, path):
    wire = bytearray()
    while not wire.endswith(b'\r\n\r\n'):
        part = peer.recv(1024)
        assert part and len(wire) < 8192
        wire.extend(part)
    first, *headers = bytes(wire[:-4]).decode('ascii').split('\r\n')
    assert first == f'GET {path} HTTP/1.1' and 'host: ' + authority in [h.lower() for h in headers]
    peer.sendall(f'HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nX-Path: {path}\r\nContent-Length: 4\r\n\r\n{path}'.encode())


def paired(peer, authority):
    conn = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    conn.initiate_connection()
    peer.sendall(conn.data_to_send())
    pending = set()
    arrivals = 0
    while True:
        wire = peer.recv(32768)
        assert wire
        for event in conn.receive_data(wire):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert fields[':method'] == 'GET' and fields[':authority'] == authority
                assert fields[':path'] == ('/warm' if arrivals == 0 else '/barrier')
                arrivals += 1
                assert arrivals <= 3
            elif isinstance(event, StreamEnded):
                pending.add(event.stream_id)
                if event.stream_id == 1 or len(pending) == 2:
                    for stream in sorted(pending, reverse=True):
                        conn.send_headers(stream, [(':status', '200'), ('content-length', '2')])
                        conn.send_data(stream, b'ok', end_stream=True)
                    pending.clear()
            elif isinstance(event, ConnectionTerminated):
                assert event.error_code == 0 and arrivals == 3 and not pending
                return
        peer.sendall(conn.data_to_send())


def multiplex(peer, authority, expected):
    conn = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    conn.initiate_connection()
    peer.sendall(conn.data_to_send())
    paths, ended = {}, set()
    answered = False
    while True:
        wire = peer.recv(32768)
        assert wire, 'EOF before GOAWAY'
        for event in conn.receive_data(wire):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert (fields[':method'], fields[':scheme'], fields[':authority']) == ('GET', 'https', authority)
                path = fields[':path']
                assert path in expected and path not in paths.values()
                paths[event.stream_id] = path
            elif isinstance(event, StreamEnded):
                assert event.stream_id in paths and event.stream_id not in ended
                ended.add(event.stream_id)
            elif isinstance(event, ConnectionTerminated):
                assert answered and event.error_code == 0
                return
        if not answered and len(ended) == len(expected):
            assert set(paths.values()) == expected
            for stream in sorted(ended, reverse=True):
                path = paths[stream]
                conn.send_headers(stream, [(':status', '103')])
                conn.send_headers(stream, [(':status', '200'), ('x-path', path), ('content-length', str(len(path)))])
                conn.send_data(stream, path.encode('ascii'))
                conn.send_headers(stream, [('x-end', path)], end_stream=True)
            answered = True
        peer.sendall(conn.data_to_send())


def serve(raw, work, authority, protocol, expected):
    with raw:
        raw.settimeout(12)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_3
        context.load_cert_chain(work / 'server.pem', work / 'server.key')
        context.set_alpn_protocols([protocol])
        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert peer.selected_alpn_protocol() == protocol
            if protocol == 'h2' and expected is None:
                paired(peer, authority)
            elif protocol == 'h2':
                multiplex(peer, authority, expected)
            else:
                http1(peer, authority, '/one')
                if not expected:
                    http1(peer, authority, '/two')
                assert peer.recv(1) == b'', 'unexpected extra HTTP/1 request'
            peer.unwrap().close()


def exercise(binary, work, name, protocols, expected):
    with socket.create_server((LOOP, 0)) as listener, ThreadPoolExecutor(max_workers=2) as workers:
        listener.settimeout(12)
        authority = f'{HOST}:{listener.getsockname()[1]}'
        env = dict(os.environ, OROS_ADAPTIVE_ORIGIN='https://' + authority, OROS_ADAPTIVE_WORK=str(work))
        command = [binary, '--filter=' + name, '--no-progress', '--no-color', '--timeout-each=25s']
        with subprocess.Popen(command, env=env) as process:
            try:
                peers = [workers.submit(serve, listener.accept()[0], work, authority, protocol, expected)
                         for protocol in protocols]
                status = process.wait(timeout=28)
                for peer in peers:
                    peer.result(timeout=18)
                assert status == 0, status
                listener.setblocking(False)
                try:
                    extra, _ = listener.accept()
                except BlockingIOError:
                    pass
                else:
                    with extra:
                        raise AssertionError('unexpected additional TCP connection')
            finally:
                if process.poll() is None:
                    process.kill()
        count = 3 if expected is None else len(expected)
        print(f'PASS {name} handshakes={len(protocols)} h2-streams={count}', flush=True)


def main(binary):
    if not __debug__:
        raise RuntimeError('peer requires assertions')
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        material(work)
        (work / 'hosts').write_text(f'{LOOP} {HOST}\n')
        exercise(binary, work, 'negotiatedHttp2SharesTheOriginWithAHeldHttp1Lease', ['http/1.1', 'h2'], {'/two'})
        exercise(binary, work, 'negotiatedHttp2SharesTheResourceLedgerWithAHeldHttp1Lease', ['http/1.1', 'h2'], {'/two'})
        exercise(binary, work, 'tenResponsesShareOneAuthenticatedMultiplexedWire', ['h2'], {f'/{i}' for i in range(10)})
        exercise(binary, work, 'twoOverlappingBodiesCompleteOnTheWarmedConnection', ['h2'], None)
        exercise(binary, work, 'fallbackReusesTheAdoptedHttp1Wire', ['http/1.1'], set())


if __name__ == '__main__':
    main(sys.argv[1])

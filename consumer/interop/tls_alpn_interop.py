#!/usr/bin/env python3
"""Drive the Oros ALPN protocol-selection consumer against an independent TLS peer.

The peer is Python's own `ssl` implementation plus `hyper-h2`. It accepts
exactly one TCP connection per case and refuses a second accept, so any
fallback handshake (or any replay of the same handshake) fails the case rather
than passing silently.

Cases per TLS version:

* ``h2`` peer          -> ``select`` reports h2 and completes one stream
* ``http/1.1`` peer    -> ``select`` reports HTTP/1.1 and completes one message
* no ALPN offer        -> ``select`` reports HTTP/1.1 with an absent selection
* peer offers only h3  -> ``select`` is rejected with no application data
* wrong root          -> ``select`` is rejected with no application data
* wrong name          -> ``select`` is rejected with no application data
* explicit h1 over an h2 peer and explicit h2 over an h1 peer are rejected
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile

from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (ConnectionTerminated, DataReceived, RequestReceived, ResponseReceived,
                       SettingsAcknowledged, StreamEnded)
from tls_native_interop import HOST, LOOP, material  # noqa: E402  (shared fixture directory)

FATAL_PEER_SOURCE = Path(__file__).resolve().parent.parent / 'native' / 'alpn_fatal_peer.c'

PAYLOAD = bytes([0xA5]) * 32


def serve_h2(peer, authority):
    wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    wire.initiate_connection()
    peer.sendall(wire.data_to_send())
    answered = acked = ended = False
    while True:
        data = peer.recv(16384)
        assert data, 'TLS EOF before h2 GOAWAY'
        for event in wire.receive_data(data):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert (fields[':method'], fields[':scheme'], fields[':authority']) == ('GET', 'https', authority)
                assert 'proxy-authorization' not in fields, 'proxy credentials escaped into origin HEADERS'
            elif isinstance(event, StreamEnded):
                ended = event.stream_id == 1
            elif isinstance(event, SettingsAcknowledged):
                acked = True
            elif isinstance(event, ConnectionTerminated):
                assert answered and acked and ended and event.error_code == 0
                return
        if not answered and ended:
            wire.send_headers(1, [(':status', '200')])
            wire.send_data(1, PAYLOAD, end_stream=True)
            answered = True
        pending = wire.data_to_send()
        if pending:
            peer.sendall(pending)


def fatal_peer(binary, work, version, server_protocol, mode):
    """A conforming non-overlap peer: the real `no_application_protocol` alert.

    RFC 7301 §3.2 makes a server with a protocol list and no common entry send a
    fatal alert. Python's `SSLContext` cannot express that, so the peer is the
    narrow C fixture in `consumer/native/alpn_fatal_peer.c`, compiled here with
    the system OpenSSL. The client must report a rejection and must not produce
    application bytes, and the fixture must confirm it sent the alert.
    """
    fixture = work / 'alpn-fatal-peer'
    if not fixture.exists():
        subprocess.run(['cc', '-std=c17', '-O2', '-Wall', '-Wextra', '-Werror',
                        str(FATAL_PEER_SOURCE), '-lssl', '-lcrypto', '-o', str(fixture)],
                       check=True, capture_output=True)
    version_arg = '12' if version == ssl.TLSVersion.TLSv1_2 else '13'
    with subprocess.Popen([str(fixture), str(work / 'server.pem'), str(work / 'server.key'),
                           server_protocol, version_arg],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as peer:
        try:
            port = int(peer.stdout.readline())
            result = subprocess.run([binary, f'https://{HOST}:{port}/binary', str(work / 'root.der'),
                                     str(work / 'hosts'), mode, 'reject'],
                                    capture_output=True, timeout=20)
            reported, errors = peer.communicate(input='\n', timeout=20)
        finally:
            if peer.poll() is None:
                peer.kill()
    # The fixture only exits 0 when it really sent the fatal alert.
    assert reported.strip() == 'RESULT fatal-alert-sent', (reported, errors[-400:])
    assert peer.returncode == 0, ('second TCP dial or wrong TLS transcript', errors[-400:])
    assert result.returncode == 3, (result.returncode, result.stdout[-300:], result.stderr[-300:])
    # An unknown-but-real peer selection must not be reinterpreted as HTTP/1.1.
    assert b'NoSharedAlpn' in result.stdout and result.stdout.startswith(b'REJECT '), result.stdout[-300:]
    assert b'PASS' not in result.stdout, result.stdout[-300:]
    print(f'PASS ALPN {version.name} mode={mode} non-overlap=real-alert '
          f'peer_alpn={server_protocol} outcome=reject:NoSharedAlpn', flush=True)


def omission_peer(binary, work, version):
    """A peer that never advertises ALPN at all: the approved fallback witness.

    This is distinct from a non-overlap peer. No `no_application_protocol`
    flight happens, no application data precedes the decision, and the client
    must complete exactly one authenticated HTTP/1.1 exchange on that one TCP
    connection.
    """
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_cert_chain(work / 'server.pem', work / 'server.key')
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as threads:
        listener.settimeout(12)
        listener.bind((LOOP, 0))
        listener.listen(1)
        port = listener.getsockname()[1]

        def serve():
            raw, _ = listener.accept()
            with raw:
                raw.settimeout(12)
                with ctx.wrap_socket(raw, server_side=True) as peer:
                    assert peer.selected_alpn_protocol() is None, 'peer advertised ALPN'
                    serve_h1(peer)
                    peer.unwrap().close()

        pending = threads.submit(serve)
        result = subprocess.run([binary, f'https://{HOST}:{port}/binary', str(work / 'root.der'),
                                 str(work / 'hosts'), 'select', 'http/1.1'],
                                capture_output=True, timeout=20)
        pending.result(timeout=20)
    assert result.returncode == 0, (result.returncode, result.stdout[-400:], result.stderr[-400:])
    assert b'alpn=absent' in result.stdout, result.stdout[-300:]
    print(f'PASS ALPN {version.name} mode=select omitted-alpn outcome=authenticated-http/1.1',
          flush=True)


def serve_h1(peer):
    request = bytearray()
    while b'\r\n\r\n' not in request:
        chunk = peer.recv(2048)
        assert chunk and len(request) < 16384, 'incomplete or oversized HTTP/1.1 request'
        request.extend(chunk)
    lines = request.split(b'\r\n')
    assert lines[0] == b'GET /binary HTTP/1.1', lines[0]
    assert not any(line.lower().startswith(b'proxy-authorization:') for line in lines)
    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n' % len(PAYLOAD) + PAYLOAD)


def case(binary, work, version, mode, expected, peer_alpn, *, name=HOST, root='root', rejection=None):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_cert_chain(work / 'server.pem', work / 'server.key')
    if peer_alpn is not None:
        ctx.set_alpn_protocols([peer_alpn])
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as threads:
        listener.settimeout(12)
        listener.bind((LOOP, 0))
        listener.listen(1)
        port = listener.getsockname()[1]

        def serve():
            raw, _ = listener.accept()
            with raw:
                raw.settimeout(12)
                try:
                    with ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
                        selected = peer.selected_alpn_protocol()
                        if rejection:
                            # No application data may follow a rejected protocol.
                            assert not peer.recv(1), 'a rejected selection received application data'
                            return
                        assert selected == peer_alpn, (selected, peer_alpn)
                        if peer_alpn == 'h2':
                            # A clean GOAWAY is the h2-level graceful evidence; the
                            # TLS close that follows is not this case's subject.
                            serve_h2(peer, f'{name}:{port}')
                            if mode == 'guarded':
                                peer.unwrap().close()
                        else:
                            serve_h1(peer)
                            # HTTP/1.1 must still end with close_notify, not a bare FIN.
                            peer.unwrap().close()
                except (ssl.SSLError, ConnectionResetError):
                    if not rejection:
                        raise

        pending = threads.submit(serve)
        command = [binary, f'https://{name}:{port}/binary', work / f'{root}.der', work / 'hosts', mode, expected]
        result = subprocess.run(command, capture_output=True, timeout=20)
        pending.result(timeout=20)
        listener.setblocking(False)
        if rejection:
            assert result.returncode == 3, (result.returncode, result.stdout[-300:], result.stderr[-300:])
            # The consumer writes the classification on stdout; the peer needs it
            # to tell a protocol refusal from an identity refusal.
            assert rejection.encode() in result.stdout and result.stdout.startswith(b'REJECT '), \
                result.stdout[-400:]
            outcome = 'reject:' + rejection
        else:
            assert result.returncode == 0, (result.returncode, result.stdout[-400:], result.stderr[-400:])
            expected_line = f'PASS {mode} '.encode()
            assert expected_line in result.stdout, result.stdout[-400:]
            if mode in ('select', 'guarded'):
                assert f'protocol={expected}'.encode() in result.stdout
            outcome = expected
        # A second TCP accept would mean a second handshake: no fallback, no replay.
        try:
            second, _ = listener.accept()
        except BlockingIOError:
            pass
        else:
            second.close()
            raise AssertionError('a second connection was opened')
    print(f'PASS ALPN {version.name} mode={mode} peer_alpn={peer_alpn or "none"} '
          f'name={"ip" if name == LOOP else name} root={root} outcome={outcome}', flush=True)


def guarded_proxy(binary, work, version, alpn, *, refused=False):
    """The first bytes belong to CONNECT; the same socket then speaks authenticated TLS."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_cert_chain(work / 'server.pem', work / 'server.key')
    if alpn is not None:
        ctx.set_alpn_protocols([alpn])
    identities = []
    ctx.set_servername_callback(lambda _peer, name, _ctx: identities.append(name))
    authority = f'{HOST}:8443'
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as threads:
        listener.settimeout(12)
        listener.bind((LOOP, 0))
        listener.listen(1)

        def serve():
            raw, _ = listener.accept()
            with raw:
                raw.settimeout(12)
                request = bytearray()
                while not request.endswith(b'\r\n\r\n'):
                    chunk = raw.recv(2048)
                    assert chunk and len(request) < 8192, request
                    request.extend(chunk)
                lines = request.decode('ascii').split('\r\n')
                assert lines[0] == f'CONNECT {authority} HTTP/1.1', lines
                assert sum(s.lower() == 'proxy-authorization: basic fixture-only' for s in lines) == 1, lines
                if refused:
                    raw.sendall(b'HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n')
                    try:
                        assert raw.recv(1) == b'', 'proxy refusal was followed by a TLS flight'
                    except ConnectionResetError:
                        pass
                    return
                raw.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
                with ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
                    assert peer.selected_alpn_protocol() == alpn
                    if alpn == 'h2':
                        serve_h2(peer, authority)
                    else:
                        serve_h1(peer)
                    with peer.unwrap() as tcp:
                        assert tcp.recv(1) == b'', 'transport was not retired after close_notify'

        pending = threads.submit(serve)
        wanted = 'reject' if refused else (alpn or 'http/1.1')
        command = [binary, f'https://{authority}/binary', work / 'root.der', work / 'hosts', 'guarded',
                   wanted, str(listener.getsockname()[1])]
        result = subprocess.run(command, capture_output=True, timeout=20)
        try:
            pending.result(timeout=20)
        except Exception as failure:
            raise AssertionError((result.returncode, result.stdout[-400:], result.stderr[-1000:])) from failure
        listener.setblocking(False)
        try:
            unexpected, _ = listener.accept()
        except BlockingIOError:
            pass
        else:
            unexpected.close()
            raise AssertionError('a second proxy dial was observed')
    if refused:
        assert result.returncode == 3 and result.stdout == b'REJECT proxy 407\n', (result.stdout, result.stderr)
        assert not identities, identities
    else:
        assert result.returncode == 0, (result.stdout, result.stderr)
        assert result.stdout == f'PASS guarded protocol={wanted} bytes={len(PAYLOAD)}\n'.encode(), result.stdout
        assert identities == [HOST], identities
    print(f'PASS guarded CONNECT {version.name} protocol={wanted} peer_alpn={alpn or "absent"} one_dial=true',
          flush=True)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('consumer', type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        material(work)
        wrong = 'other.example.test'
        # Both names resolve to loopback; only HOST is in the certificate SAN, so
        # the wrong-name case reaches the handshake and fails identity, not DNS.
        (work / 'hosts').write_text(f'{LOOP} {HOST} {wrong}\n')
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            case(binary, work, version, 'select', 'h2', 'h2')
            case(binary, work, version, 'select', 'http/1.1', 'http/1.1')
            # A peer with no ALPN extension at all: the approved fallback, with
            # its own witness so it cannot be confused with a non-overlap peer.
            omission_peer(binary, work, version)
            # A conforming peer with no common protocol sends the real fatal
            # alert; that flight must never be read as a fallback.
            fatal_peer(binary, work, version, 'h3', 'select')
            case(binary, work, version, 'select', 'reject', 'h2', name=wrong, rejection='IdentityMismatch')
            # The documented empty-offer tolerance is an explicit HTTP/1.1 rule
            # and is the only route that may negotiate nothing.
            case(binary, work, version, 'h1-none', 'http/1.1', None)
            case(binary, work, version, 'h1', 'http/1.1', 'http/1.1')
            case(binary, work, version, 'h1', 'reject', 'h2', rejection='NoSharedAlpn')
            case(binary, work, version, 'h2', 'h2', 'h2')
            case(binary, work, version, 'h2', 'reject', None, rejection='NoSharedAlpn')
            case(binary, work, version, 'h2', 'reject', 'http/1.1', rejection='NoSharedAlpn')
            case(binary, work, version, 'guarded', 'h2', 'h2')
            case(binary, work, version, 'guarded', 'http/1.1', None)
            case(binary, work, version, 'guarded', 'reject', 'h2', name=wrong, rejection='IdentityMismatch')
            case(binary, work, version, 'guarded', 'reject', 'h2', root='untrusted', rejection='CertificateUntrusted')
            fatal_peer(binary, work, version, 'h3', 'guarded')
            guarded_proxy(binary, work, version, 'h2')
            guarded_proxy(binary, work, version, 'http/1.1')
            guarded_proxy(binary, work, version, None)
            guarded_proxy(binary, work, version, None, refused=True)
    print('PASS ALPN selection: an omitted extension is authenticated HTTP/1.1 on one connection, '
          'a real no_application_protocol alert is rejected, no fallback and no second dial', flush=True)


if __name__ == '__main__':
    main()

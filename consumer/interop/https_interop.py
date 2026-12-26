#!/usr/bin/env python3
"""Run the Oros HTTPS consumer against a foreign TLS + HTTP/1.1 peer on loopback."""
import argparse
import hashlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from contextlib import contextmanager
import selectors
import socket
import ssl
import struct
import subprocess
import tempfile

from tls_native_interop import HOST, LOOP, PAYLOAD, material
from ticket_interop import client_tickets, server_tickets
from race_route_interop import race_routes
from route_interop import binding, route_material, routed
from sse_interop import expect_event_source, fixed_sse
from wss_interop import wss
from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.events import (ConnectionTerminated, DataReceived, RequestReceived, ResponseReceived,
                       SettingsAcknowledged, StreamEnded)


def serve_h2(peer, authority):
    wire = H2Connection(config=H2Configuration(client_side=False, header_encoding='ascii'))
    wire.initiate_connection()
    peer.sendall(wire.data_to_send())
    paths, ended = {}, set()
    answered = acked = False
    while True:
        data = peer.recv(16384)
        assert data, 'TLS EOF before h2 GOAWAY'
        for event in wire.receive_data(data):
            if isinstance(event, RequestReceived):
                fields = dict(event.headers)
                assert (fields[':method'], fields[':scheme'], fields[':authority']) == ('GET', 'https', authority)
                paths[event.stream_id] = fields[':path']
            elif isinstance(event, StreamEnded):
                ended.add(event.stream_id)
            elif isinstance(event, SettingsAcknowledged):
                acked = True
            elif isinstance(event, ConnectionTerminated):
                assert answered and acked and event.error_code == 0 and event.last_stream_id == 0
                return
        if not answered and ended == {1, 3}:
            assert paths == {1: '/reset', 3: '/binary'}
            wire.send_headers(3, [(':status', '200')])
            wire.send_data(3, PAYLOAD[:1], pad_length=2)
            wire.reset_stream(1, error_code=8)
            wire.send_data(3, PAYLOAD[1:], end_stream=True)
            answered = True
        pending = wire.data_to_send()
        if pending:
            peer.sendall(pending)


def exchange(binary, work, version, name, root, protocol, rejection=None, *, offer=None, source='der', extra=None, replace=None):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    certificate = 'self.pem' if source == 'pin' and root != 'unanchored' else 'server.pem'
    ctx.load_cert_chain(work / certificate, work / 'server.key')
    if protocol:
        ctx.set_alpn_protocols([protocol])
    sni = []
    ctx.set_servername_callback(lambda _sock, server_name, _ctx: sni.append(server_name))
    with socket.socket() as listener, ThreadPoolExecutor(max_workers=1) as threads:
        listener.settimeout(10)
        listener.bind((LOOP, 0)); listener.listen(1)
        port = listener.getsockname()[1]

        def serve():
            raw, _ = listener.accept()
            with raw:
                raw.settimeout(10)
                try:
                    with ctx.wrap_socket(raw, server_side=True) as peer:
                        if rejection:
                            assert not peer.recv(1), 'unverified peer received application data'
                            return
                        assert peer.selected_alpn_protocol() == protocol
                        if protocol == 'h2':
                            serve_h2(peer, f'{name}:{port}')
                            peer.unwrap().close()
                            return
                        request = bytearray()
                        while b'\r\n\r\n' not in request:
                            chunk = peer.recv(2048)
                            assert chunk and len(request) < 16384, 'incomplete or oversized HTTP request'
                            request.extend(chunk)
                        lines = request.split(b'\r\n')
                        assert lines[0] == b'GET /binary?via=tls HTTP/1.1', lines[0]
                        assert f'host: {name}:{port}'.encode() in (line.lower() for line in lines)
                        peer.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(PAYLOAD)}\r\n\r\n'.encode() + PAYLOAD)
                        peer.unwrap().close()
                except (ssl.SSLError, ConnectionResetError):
                    if not rejection:
                        raise

        peer = threads.submit(serve)
        suffix = {'bundle': 'pem', 'directory': 'dir', 'der': 'der', 'pin': 'sha256'}[source]
        rootfile = work / f'{root}.{suffix}'
        command = [binary, f'https://{name}:{port}/binary?via=tls', rootfile, work / 'hosts',
                   offer or protocol or 'none', 'capture-bundle' if replace else source]
        if extra:
            command.append(work / f'{extra}.der')
        if replace:
            with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                try:
                    with selectors.DefaultSelector() as ready:
                        ready.register(proc.stderr, selectors.EVENT_READ)
                        assert ready.select(5) and proc.stderr.readline() == b'CAPTURED\n'
                    replace(rootfile)
                    stdout, stderr = proc.communicate(b'1', timeout=12)
                    result = subprocess.CompletedProcess(command, proc.returncode, stdout, stderr)
                finally:
                    if proc.poll() is None:
                        proc.kill()
        else:
            result = subprocess.run(command, capture_output=True, timeout=12)
        try:
            peer.result(timeout=12)
        except Exception as exc:
            raise RuntimeError(f'HTTPS client exit={result.returncode}: {result.stderr[-500:]!r}') from exc
        assert sni == [None if name == LOOP else name], sni
        if rejection:
            assert result.returncode == 3 and not result.stdout and rejection in result.stderr, result.stderr[-500:]
        else:
            assert result.returncode == 0 and result.stdout == PAYLOAD, (result.returncode, result.stderr[-500:])
    print(f'PASS HTTPS {version.name} origin={"ip" if name == LOOP else name} '
          f'root={source}:{root} extra={extra or "none"} offer={offer or protocol or "none"} alpn={protocol or "none"} '
          f'outcome={"reject" if rejection else "multiplexed-body" if protocol == "h2" else "exact-body"}', flush=True)


@contextmanager
def signal_cutoff(peer, mode):
    if mode == 'clean':
        peer.setblocking(False)
        try:
            peer.unwrap()
        except ssl.SSLWantReadError:
            pass  # close_notify sent; the truncated HTTP exchange need not acknowledge it.
        yield
        return
    with socket.socket(fileno=peer.detach()) as transport:
        if mode == 'reset':
            transport.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
            transport.close()
        else:
            transport.shutdown(socket.SHUT_WR)  # Keep the read half open; send no TLS alert.
        yield


def cutoff(binary, work, version):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_cert_chain(work / 'server.pem', work / 'server.key')
    ctx.set_alpn_protocols(['http/1.1'])
    for mode in ('reset', 'unclean', 'clean'):
        with socket.socket() as listener:
            listener.settimeout(5)
            listener.bind((LOOP, 0))
            listener.listen(1)
            url = f'https://{HOST}:{listener.getsockname()[1]}/cutoff/{mode}'
            cmd = [binary, url, work / 'root.der', work / 'hosts', 'http/1.1']
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                try:
                    raw, _ = listener.accept()
                    with raw:
                        raw.settimeout(5)
                        with ctx.wrap_socket(raw, server_side=True) as peer:
                            request = bytearray()
                            while b'\r\n\r\n' not in request:
                                chunk = peer.recv(2048)
                                assert chunk and len(request) < 16384, 'incomplete or oversized cutoff request'
                                request.extend(chunk)
                            assert request.startswith(f'GET /cutoff/{mode} HTTP/1.1\r\n'.encode()), request
                            peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nab')
                            with selectors.DefaultSelector() as ready:
                                ready.register(proc.stdout, selectors.EVENT_READ)
                                assert ready.select(5) and proc.stdout.readline() == b'PREFIX\n'
                            with signal_cutoff(peer, mode):
                                stdout, stderr = proc.communicate(timeout=8)
                    assert (proc.returncode, stdout) == (0, b'PASS cutoff\n'), (proc.returncode, stderr[-600:])
                finally:
                    if proc.poll() is None:
                        proc.kill()
        print(f'PASS HTTPS {version.name} cutoff={mode} prefix=2 failed-read=0', flush=True)


def sse_cutoff(binary, work, version):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_cert_chain(work / 'server.pem', work / 'server.key')
    ctx.set_alpn_protocols(['http/1.1'])
    for mode in ('reset', 'unclean', 'clean'):
        with socket.socket() as listener:
            listener.settimeout(5)
            listener.bind((LOOP, 0))
            listener.listen(2)
            target = f'/sse-cutoff/{mode}'
            url = f'https://{HOST}:{listener.getsockname()[1]}{target}'
            cmd = [binary, url, work / 'root.der', work / 'hosts', 'http/1.1']
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                try:
                    raw, _ = listener.accept()
                    with raw:
                        raw.settimeout(5)
                        with ctx.wrap_socket(raw, server_side=True) as peer:
                            expect_event_source(peer, None, target)
                            peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 200\r\n\r\n'
                                         b'id: tls-1\ndata: first\n\n')
                            with selectors.DefaultSelector() as ready:
                                ready.register(proc.stdout, selectors.EVENT_READ)
                                assert ready.select(5) and proc.stdout.readline() == b'SSE FIRST\n'
                            with signal_cutoff(peer, mode):
                                if mode != 'unclean':
                                    second, _ = listener.accept()
                                    with second:
                                        second.settimeout(5)
                                        with ctx.wrap_socket(second, server_side=True) as renewed:
                                            expect_event_source(renewed, 'tls-1', target)
                                            renewed.sendall(fixed_sse(b'data: second\n\n'))
                                            renewed.unwrap().close()
                                stdout, stderr = proc.communicate(timeout=8)
                    assert (proc.returncode, stdout) == (0, b'PASS SSE cutoff\n'), (proc.returncode, stderr[-800:])
                    listener.setblocking(False)
                    try: extra, _ = listener.accept()
                    except BlockingIOError: pass
                    else:
                        with extra: raise AssertionError('unexpected TLS SSE reconnect')
                finally:
                    if proc.poll() is None:
                        proc.kill()
        print(f'PASS HTTPS {version.name} SSE cutoff={mode} GETs={1 if mode == "unclean" else 2}', flush=True)


def client_material(work):
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=work, stdin=subprocess.DEVNULL, capture_output=True, check=True)

    openssl('x509', '-in', 'server.pem', '-outform', 'der', '-out', 'server.der')
    openssl('pkcs8', '-topk8', '-nocrypt', '-in', 'server.key', '-outform', 'DER', '-out', 'server.pk8')
    (work / 'client.ext').write_text('basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature\n'
                                     'extendedKeyUsage=clientAuth\n')
    for ca in ('root', 'untrusted'):
        name = 'client-' + ca
        openssl('req', '-new', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
                '-keyout', name + '.key', '-out', name + '.csr', '-subj', '/CN=qualification-client')
        openssl('x509', '-req', '-in', name + '.csr', '-CA', ca + '.pem', '-CAkey', ca + '.key',
                '-set_serial', '3', '-days', '1', '-extfile', 'client.ext', '-out', name + '.pem')


def mutual_http2(peer, port):
    wire = H2Connection(config=H2Configuration(client_side=True, header_encoding='ascii'))
    wire.initiate_connection()
    wire.send_headers(1, [(':method', 'GET'), (':scheme', 'https'),
                          (':authority', f'{HOST}:{port}'), (':path', '/mutual')], end_stream=True)
    peer.sendall(wire.data_to_send())
    statuses, ended, received = [], [], bytearray()
    acked = goaway = False
    while not goaway:
        packet = peer.recv(16384)
        assert packet, 'TLS peer ended before HTTP/2 GOAWAY'
        for event in wire.receive_data(packet):
            if isinstance(event, ResponseReceived):
                statuses.append((event.stream_id, dict(event.headers)[':status']))
            elif isinstance(event, DataReceived):
                assert event.stream_id == 1
                received.extend(event.data)
            elif isinstance(event, StreamEnded):
                ended.append(event.stream_id)
            elif isinstance(event, SettingsAcknowledged):
                acked = True
            elif isinstance(event, ConnectionTerminated):
                assert event.error_code == 0 and event.last_stream_id == 1
                goaway = True
        pending = wire.data_to_send()
        if pending:
            peer.sendall(pending)
    assert acked and statuses == [(1, '200')] and ended == [1] and received == b'\x00\xfd\n'


def mutual_http1(peer):
    peer.sendall(f'GET /mutual HTTP/1.1\r\nHost: {HOST}\r\nConnection: close\r\n\r\n'.encode('ascii'))
    with peer.makefile('rb') as response:
        assert response.readline(256) == b'HTTP/1.1 200 OK\r\n'
        headers = {}
        while (line := response.readline(256)) != b'\r\n':
            assert line, 'EOF before the authenticated HTTP/1.1 head'
            name, value = line.split(b':', 1)
            headers[name.lower()] = value.strip()
        assert headers[b'content-length'] == b'3'
        assert response.read(3) == b'\x00\xfd\n' and response.read(1) == b''


def mutual(binary, work, version, ca, protocol='h2', *, mode='h2'):
    h1 = mode in ('h1', 'legacy-h1') or (mode == 'selected' and protocol == 'http/1.1')
    accepted = ca == 'root' and mode != 'mixed' and (protocol == 'h2' or h1)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ctx.maximum_version = version
    ctx.load_verify_locations(cafile=work / 'root.pem')
    offer = protocol if isinstance(protocol, list) else [protocol] if protocol is not None else []
    if offer:
        ctx.set_alpn_protocols(offer)
    if ca:
        ctx.load_cert_chain(work / f'client-{ca}.pem', work / f'client-{ca}.key')
    command = '--serve-mtls-' + mode
    with subprocess.Popen([binary, command, work / 'root.der', work / 'server.der', work / 'server.pk8'],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as server:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(server.stdout, selectors.EVENT_READ)
                assert ready.select(10), 'Oros TLS listener not ready'
                line = server.stdout.readline()
                assert line, server.stderr.read()[-1000:]
                port = int(line)
            try:
                with socket.create_connection((LOOP, port), timeout=10) as raw:
                    with ctx.wrap_socket(raw, server_hostname=HOST, suppress_ragged_eofs=False) as peer:
                        if accepted:
                            alpn = None if mode == 'legacy-h1' else 'http/1.1' if h1 else 'h2'
                            assert peer.selected_alpn_protocol() == alpn
                            if h1:
                                mutual_http1(peer)
                            else:
                                mutual_http2(peer, port)
                            peer.unwrap().close()
                        else:
                            assert not peer.recv(1), 'refused TLS connection produced HTTP data'
            except (ssl.SSLError, ConnectionResetError, BrokenPipeError):
                if accepted:
                    code = server.wait(timeout=10)
                    raise RuntimeError(f'authenticated server exit={code}: {server.stderr.read()[:1200]!r}')
            code = server.wait(timeout=10)
            lines = server.stderr.read().splitlines()
            if accepted:
                assert code == 0 and lines == [b'ADMITTED h1 request' if h1 else b'ADMITTED h2 request'], (code, lines[-5:])
            elif mode == 'mixed':
                assert code == 4 and b'REJECT CONFIG mixed ALPN' in lines, (code, lines[-5:])
                assert not any(line.startswith(b'ADMITTED ') for line in lines)
            elif protocol in ('h3', None) or (mode == 'h2' and protocol == 'http/1.1'):
                assert code == 3 and lines == [b'REJECT TLS TlsErrorCode.NoSharedAlpn'], (code, lines[-5:])
            else:
                assert code == 3 and any(line.startswith(b'REJECT TLS ') for line in lines), (code, lines[-5:])
                assert not any(line.startswith(b'ADMITTED ') for line in lines)
        finally:
            if server.poll() is None:
                server.kill()
                server.wait()
    print(f'PASS mTLS Oros server {version.name} client={ca or "absent"} offer={protocol} mode={command} '
          f'outcome={"authenticated-body" if accepted else "zero-admitted"}', flush=True)
    if mode == 'selected' and protocol == 'h3':
        print(f'PASS mutual {version.name}_disjoint: exact NoSharedAlpn, no HTTP bytes or handler', flush=True)
    if mode == 'h1' and offer == ['h2', 'http/1.1']:
        print(f'PASS mutual {version.name}_h1: dual offer selects http/1.1; exact body and close_notify', flush=True)


def pin_profiles(binary, work, wrong):
    # Derive the expected SPKI from the independent server certificate, not the provider under test.
    public = subprocess.check_output(['openssl', 'x509', '-in', work / 'server.pem', '-pubkey', '-noout'],
                                     timeout=5)
    spki = subprocess.check_output(['openssl', 'pkey', '-pubin', '-outform', 'DER'], input=public, timeout=5)
    digest = hashlib.sha256(spki).digest()
    pin = work / 'leaf.sha256'
    pin.write_bytes(digest)
    # The matching certificate is the only trust anchor. Use the same SPKI
    # in a complete self-signed chain and in an issuer-signed, incomplete one.
    (work / 'unanchored.sha256').write_bytes(digest)
    # No issuer key-usage restriction: the leaf also signs its own certificate.
    (work / 'self.ext').write_text(f'extendedKeyUsage=serverAuth\nsubjectAltName=DNS:{HOST}\n')
    subprocess.run(['openssl', 'x509', '-req', '-in', 'server.csr', '-signkey', 'server.key',
                    '-days', '1', '-extfile', 'self.ext', '-out', 'self.pem'],
                   cwd=work, capture_output=True, timeout=5, check=True)
    (work / 'other.sha256').write_bytes(bytes([digest[0] ^ 1]) + digest[1:])
    hello = subprocess.check_output([binary, '--client-hello', pin], timeout=10)
    assert hello == b'PASS client-hello modern strict13 pinned\n', hello
    print(hello.decode('ascii').strip(), flush=True)
    for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
        exchange(binary, work, version, HOST, 'leaf', 'http/1.1', source='pin')
        exchange(binary, work, version, wrong, 'leaf', 'http/1.1', b'TLS identity mismatch', source='pin')
        exchange(binary, work, version, HOST, 'other', 'http/1.1', b'TLS certificate untrusted', source='pin')
        exchange(binary, work, version, HOST, 'unanchored', 'http/1.1', b'TLS certificate untrusted', source='pin')
        print(f'PASS pin profiles {version.name}: matching leaf, wrong name, wrong digest, incomplete chain', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('consumer', type=Path)
    binary = parser.parse_args().consumer.resolve(strict=True)
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        material(work)
        client_material(work)
        route_material(work)
        binding(binary, work)
        for ca in ('root', 'untrusted'):
            indexed = work / f'{ca}.dir'
            indexed.mkdir()
            subject = subprocess.check_output(['openssl', 'x509', '-subject_hash', '-noout',
                                               '-in', work / f'{ca}.pem'], text=True).strip()
            (indexed / f'{subject}.0').symlink_to(work / f'{ca}.pem')
        def check_source(mode, path, ok, extra=None):
            args = [binary, '--check-trust', mode, path]
            if extra:
                args.append(extra)
            got = subprocess.run(args, capture_output=True, timeout=5)
            assert got.returncode == (0 if ok else 3), (got.returncode, got.stderr[-400:])
            if not ok:
                assert b'REJECT TRUST' in got.stderr, got.stderr[-400:]
        (work / 'partial.pem').write_bytes((work / 'root.pem').read_bytes() + b'-----BEGIN CERTIFICATE-----\nAAA\n')
        (work / 'bad.der').write_bytes(b'not DER')
        check_source('bundle', work / 'partial.pem', False, work / 'root.der')
        check_source('bundle', work / 'root.pem', False, work / 'bad.der')
        (work / 'wrong-index').mkdir()
        (work / 'wrong-index' / '00000000.0').symlink_to(work / 'root.pem')
        check_source('directory', work / 'wrong-index', False)
        print('PASS system trust: partial system PEM, invalid custom DER, and wrong indexed subject refused', flush=True)
        subprocess.run(['openssl', 'x509', '-in', work/'root.pem', '-addreject', 'serverAuth',
                        '-trustout', '-out', work/'reject.pem'], check=True)
        wrong = 'other.example.test'
        (work / 'hosts').write_text(f'{LOOP} {HOST} {wrong}\n')
        pin_profiles(binary, work, wrong)
        a, b = (work / 'root.pem').read_bytes(), (work / 'untrusted.pem').read_bytes()
        width = max(len(a), len(b))
        (work / 'rotating.pem').write_bytes(a.ljust(width, b'\n'))
        exchange(binary, work, ssl.TLSVersion.TLSv1_3, HOST, 'rotating', 'http/1.1',
                 source='bundle', replace=lambda path: path.write_bytes(b.ljust(width, b'\n')))
        exchange(binary, work, ssl.TLSVersion.TLSv1_3, HOST, 'rotating', 'http/1.1',
                 b'TLS certificate untrusted', source='bundle', replace=Path.unlink)
        print('PASS same-size CA replacement followed by removal: original capture accepts; recapture refuses', flush=True)
        for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
            exchange(binary, work, version, HOST, 'root', 'http/1.1')
            cutoff(binary, work, version)
            sse_cutoff(binary, work, version)
            for source in ('bundle', 'directory'):
                exchange(binary, work, version, HOST, 'root', 'http/1.1', source=source)
                exchange(binary, work, version, HOST, 'untrusted', 'http/1.1', b'TLS certificate untrusted', source=source)
                exchange(binary, work, version, HOST, 'untrusted', 'http/1.1', source=source, extra='root')
                exchange(binary, work, version, HOST, 'root', 'http/1.1', source=source, extra='untrusted')
            exchange(binary, work, version, HOST, 'reject', 'http/1.1', b'TLS certificate untrusted', source='bundle')
            exchange(binary, work, version, LOOP, 'root', None)
            exchange(binary, work, version, HOST, 'root', None, b'TLS no shared ALPN', offer='http/1.1')
            exchange(binary, work, version, HOST, 'untrusted', 'http/1.1', b'TLS certificate untrusted')
            exchange(binary, work, version, wrong, 'root', 'http/1.1', b'TLS identity mismatch')
            exchange(binary, work, version, HOST, 'root', 'h2')
            exchange(binary, work, version, HOST, 'root', 'http/1.1', b'TLS no shared ALPN', offer='h2')
            exchange(binary, work, version, HOST, 'root', None, b'TLS no shared ALPN', offer='h2')
            exchange(binary, work, version, HOST, 'untrusted', 'h2', b'TLS certificate untrusted')
            exchange(binary, work, version, wrong, 'root', 'h2', b'TLS identity mismatch')
            for ca in ('root', 'untrusted', None):
                mutual(binary, work, version, ca)
            mutual(binary, work, version, 'root', 'http/1.1')
            mutual(binary, work, version, 'root', mode='mixed')
            for protocol in ('h2', 'http/1.1', None, 'h3'):
                mutual(binary, work, version, 'root', protocol, mode='selected')
            mutual(binary, work, version, None, 'http/1.1', mode='selected')
            mutual(binary, work, version, 'root', ['h2', 'http/1.1'], mode='h1')
            mutual(binary, work, version, 'root', None, mode='legacy-h1')
            mutual(binary, work, version, 'root', ['h2', 'http/1.1'], mode='legacy-h1')
            server_tickets(binary, work, version)
            client_tickets(binary, work, version)
            routed(binary, work, version)
            wss(binary, work, version)
        race_routes(binary, work, serve_h2)


if __name__ == '__main__':
    main()

"""Foreign TLS peer for the isolated HTTP/1 pool partition test."""
from contextlib import ExitStack
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile

from h2_client_mtls_rotation_interop import client_leaf
from tls_native_interop import HOST, LOOP, material


def listen(stack):
    listener = stack.enter_context(socket.socket())
    listener.bind((LOOP, 0))
    listener.listen(2)
    listener.settimeout(8)
    return listener


def head(peer, line, authority, close=False):
    data = bytearray()
    while not data.endswith(b'\r\n\r\n'):
        part = peer.recv(1024)
        if not part or len(data) + len(part) > 8192:
            raise AssertionError('truncated or oversized request head')
        data.extend(part)
    start, *headers = bytes(data[:-4]).decode('ascii').split('\r\n')
    assert start == line, (start, line)
    fields = [field.lower() for field in headers]
    assert fields.count('host: ' + authority) == 1, fields
    assert ('connection: close' in fields) == close, fields


def exchange(peer, authority, path, body, close):
    head(peer, f'GET /{path} HTTP/1.1', authority, close)
    peer.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n' % len(body) + body)


def end(peer):
    try:
        assert peer.recv(1) == b'', 'application data on a retired wire'
        peer.unwrap().close()
    except (ssl.SSLEOFError, ConnectionResetError, BrokenPipeError):
        # Security replacement aborts the old wire rather than waiting for close_notify.
        pass


def serve(listener, context, authority, scenario, certificate):
    raw, _ = listener.accept()
    with raw:
        raw.settimeout(8)
        if scenario == 'proxy':
            head(raw, f'CONNECT {authority} HTTP/1.1', authority)
            raw.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
        if scenario == 'forbidden':
            try:
                with context.wrap_socket(raw, server_side=True):
                    raise AssertionError('untrusted handshake succeeded')
            except ssl.SSLError as error:
                # AWS-LC may abort the TCP stream without flushing an alert. Only
                # the client's typed CertificateUntrusted assertion proves why.
                assert error.reason in ('TLSV1_ALERT_UNKNOWN_CA', 'SSLV3_ALERT_CERTIFICATE_UNKNOWN',
                                        'UNEXPECTED_EOF_WHILE_READING'), error
                print(f'REJECT handshake={error.reason} http=0', flush=True)
            return
        with context.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False) as peer:
            assert not peer.session_reused and peer.selected_alpn_protocol() is None
            assert peer.getpeercert(binary_form=True) == certificate
            if scenario == 'proxy':
                exchange(peer, authority, 'one', b'secure-one', False)
                exchange(peer, authority, 'two', b'secure-two', True)
            else:
                bodies = {'authenticated': b'leaf', 'anonymous': b'none', 'provider': b'fresh', 'restored': b'restored'}
                exchange(peer, authority, scenario, bodies[scenario], scenario == 'restored')
                if scenario == 'authenticated':
                    exchange(peer, authority, 'unchanged', b'same-leaf', False)
            end(peer)


def exercise(binary, work):
    material(work)
    client_leaf(work)
    (work / 'hosts').write_text(f'{LOOP} {HOST}\n')
    (work / 'proxies').write_text(f'{LOOP} first.example.test second.example.test\n')
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(work / 'server.pem', work / 'server.key')
    context.load_verify_locations(work / 'root.pem')
    context.verify_mode = ssl.CERT_OPTIONAL
    context.set_alpn_protocols(['h2', 'http/1.1'])
    names = []
    context.set_servername_callback(lambda _peer, name, _ctx: names.append(name))
    with ExitStack() as stack:
        direct, first, second = [listen(stack) for _ in range(3)]
        authority = f'{HOST}:{direct.getsockname()[1]}'
        env = dict(os.environ, OROS_PARTITION_URL='https://' + authority, OROS_PARTITION_WORK=str(work),
                   OROS_FIRST_PROXY=str(first.getsockname()[1]), OROS_SECOND_PROXY=str(second.getsockname()[1]))
        cmd = [binary, '--filter=realTlsPartitionsReuseOnlyTheSelectedAuthenticatedWire', '--no-progress',
               '--no-color', '--timeout-each=30s']
        with subprocess.Popen(cmd, env=env) as process:
            try:
                for listener in (first, second):
                    serve(listener, context, authority, 'proxy', None)
                for name in ('authenticated', 'anonymous', 'provider', 'forbidden', 'restored'):
                    cert = (work / 'client.der').read_bytes() if name == 'authenticated' else None
                    serve(direct, context, authority, name, cert)
                status = process.wait(timeout=8)
                if status != 0:
                    raise RuntimeError(f'client exited with {status}')
                assert names == [HOST] * 7, names
                for listener in (direct, first, second):
                    listener.setblocking(False)
                    try:
                        extra, _ = listener.accept()
                    except BlockingIOError:
                        continue
                    with extra:
                        raise AssertionError('extra connection')
            finally:
                if process.poll() is None:
                    process.kill()
    print('PASS H1 proxies=2 requests-per-tunnel=2 direct=5 leaf=exact wrong-role=reused anonymous=none trust=refused restored=yes')


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('requires Python assertions')
    with tempfile.TemporaryDirectory() as folder:
        exercise(Path(sys.argv[1]).resolve(strict=True), Path(folder))
